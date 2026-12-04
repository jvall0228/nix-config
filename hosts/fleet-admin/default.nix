# fleet-admin: homelab VM (Proxmox, OVMF + vTPM) that holds admin API tokens
# for the personal infra and lets a local agent use them only through `fa`.
# Setup and token steps: docs/fleet-admin.md. Nothing here is site-specific;
# account ids, zones and the Proxmox URL live in /etc/fleet-admin/site.json on
# the box, and tokens in /etc/credstore.encrypted (TPM-sealed), never in Git.
{ pkgs, user, config, lib, ... }:
let
  sshKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHznnU/MK5vP++fgL197Ghc9RVB9PI8o+qoGnCVUNAgy"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEaaVvW4CkusjcsY1X+vwKJ+vUFrhJ3OSTtTHJs9BbbK ShellFish@iPad-20012026"
  ];

  # First install only: SSH is open on the LAN so you can reach the VM before
  # it has joined the tailnet. Once `tailscale up` works, set this to false and
  # redeploy; SSH is then reachable only over tailscale0.
  lanSshForSetup = true;
in
{
  imports = [ ./hardware-configuration.nix ];

  networking.hostName = "fleet-admin";

  services.fleetAdmin = {
    enable = true;
    # Add a key of its own for the agent here (not one of sshKeys), so
    # anything holding your everyday SSH agent can't log in as the agent.
    agentAuthorizedKeys = [ ];
    # Set to the Proxmox host's systemd-journal-remote endpoint (see the
    # runbook) so the audit trail also lives outside this VM.
    auditUploadUrl = null;
  };

  # UEFI (OVMF) boot.
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.configurationLimit = 10;
  boot.loader.efi.canTouchEfiVariables = true;

  services.qemuGuest.enable = true;

  # vTPM: systemd-creds seals the fa-* tokens to it.
  security.tpm2.enable = true;

  # ── Network: tailnet only ────────────────────────────────
  networking.firewall.enable = true;
  networking.firewall.allowedTCPPorts = lib.optionals lanSshForSetup [ 22 ];
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 22 ];

  # Plain tailscaled. Tailscale SSH stays off (no --ssh), so logins go through
  # OpenSSH and its keys. Join once from the console or the setup SSH session:
  #   sudo tailscale up
  services.tailscale = {
    enable = true;
    openFirewall = true; # UDP 41641 for direct links
  };

  services.openssh = {
    enable = true;
    openFirewall = false; # opened above, per interface
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      AllowUsers = [ user config.services.fleetAdmin.agentUser ];
      LogLevel = "VERBOSE";
    };
  };

  services.fail2ban.enable = true;

  # ── Users ───────────────────────────────────────────────
  # You: deploys and admin, and not a broker client (use the agent's login
  # to call fa). The agent user (fleetagent) comes from the module and is not
  # in wheel.
  users.users.${user} = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    shell = pkgs.bash;
    openssh.authorizedKeys.keys = sshKeys;
    # Set at install with nixos-anywhere --extra-files (see the runbook), so
    # the hash never goes in this repo.
    hashedPasswordFile = "/etc/fleet-admin/owner-password.hash";
  };

  # Unlike the other hosts, sudo asks for that password here: this box holds
  # the admin tokens, so your SSH key alone shouldn't be enough for root.
  security.sudo.execWheelOnly = true;
  security.sudo.wheelNeedsPassword = true;

  # ── No pulling from GitHub ──────────────────────────────
  # All agents share the GitHub login, so this box never deploys itself from
  # GitHub. You build and push reviewed commits from your laptop:
  #   nixos-rebuild switch --flake .#fleet-admin --target-host <user>@fleet-admin --sudo --ask-sudo-password
  system.autoUpgrade.enable = false;

  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";

  environment.systemPackages = with pkgs; [ git curl jq htop tpm2-tools ];

  warnings = lib.optional lanSshForSetup
    "fleet-admin: lanSshForSetup is on, so SSH is open on the LAN. Turn it off once the VM is on the tailnet.";

  # First installed on 25.11. Don't change after install.
  system.stateVersion = "25.11";
}
