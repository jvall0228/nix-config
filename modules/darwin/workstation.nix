# A Mac someone sits at: Dock, Finder, keyboard and trackpad, Touch ID sudo,
# and the GUI apps. Import alongside core.nix (see hosts/macbook-pro).
{ pkgs, ... }:
{
  # ── Security ──
  security.pam.services.sudo_local.touchIdAuth = true;

  # ── System preferences ──
  system.defaults = {
    dock = {
      autohide = true;
      autohide-delay = 0.0;
      autohide-time-modifier = 0.2;
      mru-spaces = false;
      orientation = "bottom";
      show-recents = false;
      tilesize = 48;
      minimize-to-application = true;
    };

    finder = {
      AppleShowAllExtensions = true;
      AppleShowAllFiles = true;
      FXPreferredViewStyle = "clmv";
      FXEnableExtensionChangeWarning = false;
      QuitMenuItem = true;
      ShowPathbar = true;
      ShowStatusBar = true;
      _FXShowPosixPathInTitle = true;
    };

    NSGlobalDomain = {
      AppleShowAllExtensions = true;
      AppleInterfaceStyle = "Dark";
      AppleShowScrollBars = "Always";
      ApplePressAndHoldEnabled = false; # disable press-and-hold, enable key repeat
      NSAutomaticCapitalizationEnabled = false;
      NSAutomaticSpellingCorrectionEnabled = false;
      NSAutomaticPeriodSubstitutionEnabled = false;
      NSAutomaticDashSubstitutionEnabled = false;
      NSAutomaticQuoteSubstitutionEnabled = false;
      InitialKeyRepeat = 15;
      KeyRepeat = 2;
      "com.apple.keyboard.fnState" = true;
      "com.apple.mouse.tapBehavior" = 1;
      "com.apple.trackpad.enableSecondaryClick" = true;
    };

    trackpad = {
      Clicking = true;
      TrackpadRightClick = true;
      TrackpadThreeFingerDrag = true;
    };

    screencapture = {
      location = "~/Pictures/Screenshots";
      type = "png";
      disable-shadow = true;
    };
  };

  # ── Homebrew GUI apps (Homebrew itself is enabled in core.nix) ──
  homebrew = {
    taps = [
      "nikitabobko/tap"
    ];

    casks = [
      "aerospace"
      "firefox"
      "bitwarden"
      "discord"
      "spotify"
      "obsidian"
      "visual-studio-code"
      "slack"
      "telegram"
      "raycast"
    ];
  };

  # ── System packages (Darwin-specific CLI tools) ──
  environment.systemPackages = with pkgs; [
    pam-reattach # Touch ID in tmux
  ];
}
