{ lib, headless ? false, ... }:
{
  # Aerospace is a GUI tiling WM: skip its config on headless Macs (mac-mini).
  imports = lib.optionals (!headless) [
    ./aerospace.nix
  ];

  # ── Zsh configuration (macOS default shell) ──
  programs.zsh = {
    enable = true;
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
  };
}
