# fleet-admin on NixOS: the homelab VM (hosts/fleet-admin), the later home for
# the broker. Your Mac runs it for now (modules/darwin/fleet-admin.nix).
#
#   fleet-admin       system user that runs the daemon and reads the tokens
#   fleetagent        login for the agent harness; no sudo, no tokens, only
#                     allowed to talk to the socket
#   fa-clients        group allowed to use /run/fleet-admin/fa.sock
#   tokens            systemd credentials named fa-* in
#                     /etc/credstore.encrypted, sealed to the VM's TPM.
#                     Never in this repo, not even encrypted.
#   site file         /etc/fleet-admin/site.json, written by hand on the box.
#   audit             /var/log/fleet-admin/audit.jsonl (append-only flag) and
#                     the journal; optionally shipped to another machine.
#
# Setup: docs/fleet-admin.md.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.fleetAdmin;
  auditFile = "/var/log/fleet-admin/audit.jsonl";

  # Runs as root before the daemon: make the audit file append-only, so the
  # daemon (and anything that compromises it) can add lines but not rewrite
  # them. Once the flag is set chown/chmod fail, so only create it once.
  # (Append-only also means no rotation; phase 1 writes one line per call.)
  prepareAudit = pkgs.writeShellScript "fleet-admin-prepare-audit" ''
    set -eu
    if [ ! -e ${auditFile} ]; then
      install -m 0640 -o fleet-admin -g fleet-admin /dev/null ${auditFile}
    fi
    ${pkgs.e2fsprogs}/bin/chattr +a ${auditFile}
  '';
in
{
  imports = [ ../shared/fleet-admin/options.nix ];

  options.services.fleetAdmin = {
    agentAuthorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        SSH keys allowed to log in as the agent user. Use a key of its own,
        not your everyday one, so whatever holds your SSH agent can't log in
        as the agent too.
      '';
    };

    auditUploadUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "http://pve-host.your-tailnet.ts.net:19532";
      description = ''
        systemd-journal-remote endpoint on another homelab machine (e.g. the
        Proxmox host). When set, the journal, including every AUDIT line, is
        uploaded there, out of the VM's reach.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !config.system.autoUpgrade.enable;
        message = "fleet-admin: system.autoUpgrade must stay off. Every agent shares the GitHub login, so pulling from GitHub would let any of them change this box. Deploy reviewed commits yourself.";
      }
    ];

    warnings = lib.optional (cfg.auditUploadUrl == null)
      "fleet-admin: auditUploadUrl is unset, so the audit log lives only on this machine.";

    users.groups.fleet-admin = { };
    users.groups.${cfg.clientGroup} = { };

    users.users.fleet-admin = {
      isSystemUser = true;
      group = "fleet-admin";
      description = "Fleet-admin broker (holds tokens)";
    };

    users.users.${cfg.agentUser} = {
      isNormalUser = true;
      description = "Fleet-admin agent (no tokens, no sudo)";
      extraGroups = [ cfg.clientGroup ];
      openssh.authorizedKeys.keys = cfg.agentAuthorizedKeys;
    };

    environment.systemPackages = [ cfg.package ] ++ cfg.agentPackages;

    environment.etc."fleet-admin/policy.json".source = cfg.policyFile;
    environment.etc."fleet-admin/AGENT.md".source = ../shared/fleet-admin/agent.md;

    # The agent harness reads its instructions from ~/.claude/CLAUDE.md.
    systemd.tmpfiles.rules = let home = config.users.users.${cfg.agentUser}.home; in [
      "d ${home}/.claude 0700 ${cfg.agentUser} users -"
      "L+ ${home}/.claude/CLAUDE.md - - - - /etc/fleet-admin/AGENT.md"
      "d /etc/credstore.encrypted 0700 root root -"
    ];

    systemd.sockets.fleet-admin = {
      description = "Fleet-admin broker socket";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/run/fleet-admin/fa.sock" ];
      socketConfig = {
        SocketUser = "fleet-admin";
        SocketGroup = cfg.clientGroup;
        SocketMode = "0660";
        DirectoryMode = "0755";
      };
    };

    systemd.services.fleet-admin = {
      description = "Fleet-admin broker";
      requires = [ "fleet-admin.socket" ];
      after = [ "fleet-admin.socket" "network-online.target" ];
      # A policy change only swaps the /etc link; restart so it takes effect.
      restartTriggers = [ cfg.policyFile ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        User = "fleet-admin";
        Group = "fleet-admin";
        ExecStartPre = [ "+${prepareAudit}" ];
        ExecStart = "${cfg.package}/bin/fa serve --policy /etc/fleet-admin/policy.json --site /etc/fleet-admin/site.json --audit ${auditFile}";
        Restart = "on-failure";
        RestartSec = 5;

        # Tokens: every fa-* credential in /etc/credstore.encrypted (or
        # /etc/credstore) is decrypted into this service's private
        # $CREDENTIALS_DIRECTORY. Missing ones are skipped, not fatal.
        ImportCredential = "fa-*";

        LogsDirectory = "fleet-admin";
        LogsDirectoryMode = "0750";

        # systemd services don't inherit the login environment, so point
        # Python's TLS at the system CA bundle explicitly.
        Environment = [ "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt" ];

        # Hardening: a network client that reads a few files and writes one.
        UMask = "0077";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RemoveIPC = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" ];
        SystemCallErrorNumber = "EPERM";
      };
    };

    services.journald.upload = lib.mkIf (cfg.auditUploadUrl != null) {
      enable = true;
      settings.Upload.URL = cfg.auditUploadUrl;
    };
  };
}
