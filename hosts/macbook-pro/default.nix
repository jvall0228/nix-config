{ user, pkgs, ... }:
{
  networking.hostName = "macbook-pro";
  networking.localHostName = "macbook-pro";
  networking.computerName = "macbook-pro";

  users.users.${user} = {
    uid = 501; # macOS default first user UID
    home = "/Users/${user}";
    shell = pkgs.zsh;
    description = user;
  };
  users.knownUsers = [ user ];

  # Fleet admin broker (fa) and its agent user, here for now; the homelab VM
  # (hosts/fleet-admin) is the later home. Setup: docs/fleet-admin.md.
  services.fleetAdmin.enable = true;

  system.stateVersion = 6; # nix-darwin: integer, not string. Never change.
}
