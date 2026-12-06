# Settings every Mac gets, workstation or server. Desktop-only settings (Dock,
# Finder, keyboard, casks, Touch ID) are in workstation.nix; always-on settings
# for a headless box are in server.nix.
{ user, ... }:
{
  # ── Primary user (required for user-level system.defaults and homebrew) ──
  system.primaryUser = user;

  # ── Nix garbage collection (Darwin-specific launchd interval) ──
  nix.gc = {
    automatic = true;
    interval = [{ Hour = 4; Minute = 0; }]; # daily at 04:00
    options = "--delete-older-than 14d"; # more aggressive than NixOS (store grows faster without optimise)
  };

  # ── System preferences ──
  system.defaults = {
    loginwindow.GuestEnabled = false;

    # ── Screen lock ──
    screensaver = {
      askForPassword = true;
      askForPasswordDelay = 0; # require password immediately
    };

    CustomUserPreferences = {
      "com.apple.desktopservices" = {
        DSDontWriteNetworkStores = true;
        DSDontWriteUSBStores = true;
      };
    };
  };

  # ── Firewall (new API replacing system.defaults.alf) ──
  networking.applicationFirewall = {
    enable = true;
    enableStealthMode = true;
    allowSigned = true;
    allowSignedApp = false; # block unsigned downloaded apps
  };

  # ── Disable startup sound ──
  system.startup.chime = false;

  # ── Homebrew (for what Nix lacks; casks are per role) ──
  homebrew = {
    enable = true;

    onActivation = {
      autoUpdate = true;
      upgrade = true;
      cleanup = "uninstall"; # remove unlisted casks, but don't zap data
    };
  };

  # ── Enable zsh system-wide (macOS default shell) ──
  programs.zsh.enable = true;
}
