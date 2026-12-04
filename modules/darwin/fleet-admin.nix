# fleet-admin on macOS: runs the broker on your Mac for now, until the homelab
# VM (hosts/fleet-admin, modules/nixos/fleet-admin.nix) takes over. Same fa.py,
# same op list and policy, same option names.
#
#   _fleetadmin       hidden role user that runs the daemon (launchd) and is
#                     the only user that can read the token files
#   fleetagent        hidden user the admin agent runs as; no sudo, no tokens,
#                     only allowed to talk to the socket. Your own user isn't
#                     in fa-clients, so your everyday sessions can't call fa.
#                     They can still reach root (sudo with Touch ID, or the
#                     nix daemon while you're in trusted-users), so this keeps
#                     tokens from the agent, not from your own account.
#   fa-clients        group allowed into /var/db/fleet-admin/run
#   tokens            files named fa-* in /var/db/fleet-admin/credentials,
#                     mode 0600, owned by _fleetadmin. Never in this repo.
#   site file         /var/db/fleet-admin/site.json, written by hand.
#   audit             /var/log/fleet-admin/audit.jsonl with the system
#                     append-only flag (sappnd), plus fa.log for daemon output.
#
# Why a separate user rather than your login Keychain: every agent on this Mac
# runs as you, so anything that can run `security find-generic-password` as
# you is one click-through prompt from a token. Files owned by a role user sit
# behind the OS user boundary instead (reading them needs your password or
# Touch ID), and they're the same layout systemd hands the daemon on the VM.
#
# Setup: docs/fleet-admin.md.
{ config, lib, ... }:
let
  cfg = config.services.fleetAdmin;
  base = "/var/db/fleet-admin";
  credDir = "${base}/credentials";
  runDir = "${base}/run";
  logDir = "/var/log/fleet-admin";
  auditFile = "${logDir}/audit.jsonl";
  agentHome = "/Users/${cfg.agentUser}";
in
{
  imports = [ ../shared/fleet-admin/options.nix ];

  options.services.fleetAdmin.ids = lib.mkOption {
    type = lib.types.attrsOf lib.types.int;
    default = { broker = 450; agent = 451; clients = 451; };
    description = ''
      uid/gid for the role user (broker; also its group's gid), the agent
      user (agent) and the client group (clients). Check they're free first:
      `dscl . -list /Users UniqueID` and `dscl . -list /Groups PrimaryGroupID`.
    '';
  };

  config = lib.mkIf cfg.enable {
    users.knownGroups = [ "_fleetadmin" cfg.clientGroup ];
    users.knownUsers = [ "_fleetadmin" cfg.agentUser ];

    users.groups._fleetadmin = {
      gid = cfg.ids.broker;
      description = "Fleet-admin broker";
    };
    users.groups.${cfg.clientGroup} = {
      gid = cfg.ids.clients;
      members = [ cfg.agentUser ];
      description = "Fleet-admin socket clients";
    };

    users.users._fleetadmin = {
      uid = cfg.ids.broker;
      gid = cfg.ids.broker;
      isHidden = true;
      home = "/var/empty";
      shell = "/usr/bin/false";
      description = "Fleet-admin broker (holds tokens)";
    };
    users.users.${cfg.agentUser} = {
      uid = cfg.ids.agent;
      gid = 20; # staff, like any standard user
      isHidden = true;
      home = agentHome;
      createHome = true;
      shell = "/bin/zsh"; # macOS zsh; nix-darwin's /etc/zshenv puts the nix profile on PATH
      description = "Fleet-admin agent (no tokens, no sudo)";
    };

    environment.systemPackages = [ cfg.package ] ++ cfg.agentPackages;

    environment.etc."fleet-admin/policy.json".source = cfg.policyFile;
    environment.etc."fleet-admin/AGENT.md".source = ../shared/fleet-admin/agent.md;

    # `sudo -iu fleetagent` gets its own pseudo-terminal, so the agent can't
    # push keystrokes into the terminal you started it from.
    security.sudo.extraConfig = ''
      Defaults>${cfg.agentUser} use_pty
    '';

    # Directories, the append-only audit file and the agent's instructions.
    # Runs as root on every darwin-rebuild switch, after users exist.
    system.activationScripts.postActivation.text = lib.mkAfter ''
      echo "setting up fleet-admin..." >&2
      mkdir -p ${base} ${credDir} ${runDir} ${logDir}
      chown root:wheel ${base};                  chmod 0755 ${base}
      chown _fleetadmin:_fleetadmin ${credDir};  chmod 0700 ${credDir}
      # A new file on macOS takes its directory's group, so the socket the
      # daemon creates here belongs to ${cfg.clientGroup}.
      chown _fleetadmin:${cfg.clientGroup} ${runDir}; chmod 0750 ${runDir}
      chown _fleetadmin:_fleetadmin ${logDir};   chmod 0750 ${logDir}
      if [ ! -e ${auditFile} ]; then
        install -m 0640 -o _fleetadmin -g _fleetadmin /dev/null ${auditFile}
      fi
      # System append-only: the daemon can add lines but not rewrite them.
      chflags sappnd ${auditFile}

      # Done as the agent, never as root: the agent owns its home, and root
      # following a symlink it planted there could hand it the token directory.
      if [ -d ${agentHome} ]; then
        /usr/bin/sudo -u ${cfg.agentUser} /bin/sh -c \
          'umask 077; mkdir -p ${agentHome}/.claude && chmod 0700 ${agentHome}/.claude && ln -sfn /etc/fleet-admin/AGENT.md ${agentHome}/.claude/CLAUDE.md' \
          || echo "fleet-admin: couldn't set up ${agentHome}/.claude" >&2
      fi

      # Pick up new token files or policy without a reboot.
      launchctl kickstart -k system/org.nixos.fleet-admin 2>/dev/null || true
    '';

    launchd.daemons.fleet-admin.serviceConfig = {
      ProgramArguments = [
        "${cfg.package}/bin/fa" "serve"
        "--socket" "${runDir}/fa.sock"
        "--policy" "/etc/fleet-admin/policy.json"
        "--site" "${base}/site.json"
        "--audit" auditFile
      ];
      UserName = "_fleetadmin";
      GroupName = "_fleetadmin";
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 10;
      ProcessType = "Background";
      Umask = 63; # 0077
      EnvironmentVariables = {
        CREDENTIALS_DIRECTORY = credDir;
        SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
      };
      StandardOutPath = "${logDir}/fa.log";
      StandardErrorPath = "${logDir}/fa.log";
    };
  };
}
