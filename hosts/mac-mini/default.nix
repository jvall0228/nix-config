# Mac mini (Apple silicon): always-on box for Hermes Agent. Setup and what to fill
# in: docs/mac-mini-hermes.md.
{ user, pkgs, ... }:
{
  networking.hostName = "mac-mini";
  networking.localHostName = "mac-mini";
  networking.computerName = "mac-mini";

  users.users.${user} = {
    uid = 501; # macOS default first user UID
    home = "/Users/${user}";
    shell = pkgs.zsh;
    description = user;
    # Your SSH public key(s) for Remote Login (public keys are safe to commit).
    # openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA... you@laptop" ];
  };
  users.knownUsers = [ user ];

  # Hermes Agent gateway, from boot, as the hidden `hermes` user.
  services.hermesGateway.enable = true;

  # Later, not built yet: the fleet admin sandbox can move here from the
  # MacBook by importing ../../modules/darwin/fleet-admin.nix in flake.nix and
  # setting services.fleetAdmin.enable = true (uids 450/451; hermes is 452).
  # The event router's local receivers (Hermes webhook on 127.0.0.1:8644, agy,
  # the Claude CLI) would also live here, loopback only.

  system.stateVersion = 6; # nix-darwin: integer, not string. Never change.
}
