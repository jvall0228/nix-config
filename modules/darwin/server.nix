# An always-on, mostly headless Mac (the Mac mini). Import alongside core.nix
# instead of workstation.nix.
#
#   power       never sleeps, starts again by itself after a power cut or a freeze
#   remote      macOS Remote Login (keys only, your user only) plus Tailscale's
#               open-source daemon, which runs before anyone logs in and can
#               also serve Tailscale SSH
#   updates     macOS checks for updates but never installs them on its own,
#               so the box doesn't reboot itself into a FileVault unlock screen
#
# FileVault: with it on (the default), a reboot from a power cut stops at the
# disk-unlock screen until someone types a password at the Mac. Planned
# reboots can skip that with `sudo fdesetup authrestart`. See
# docs/mac-mini-hermes.md for the trade-off.
{ user, ... }:
{
  # ── Power ──
  power = {
    sleep = {
      computer = "never";
      display = 10; # minutes; the display sleeping doesn't sleep the Mac
      harddisk = "never";
    };
    restartAfterPowerFailure = true;
    restartAfterFreeze = true;
  };

  # ── Remote access ──
  # Apple's sshd. nix-darwin writes this to /etc/ssh/sshd_config.d/, which
  # Apple's sshd_config includes at its top; sshd keeps the first value it
  # sees, so confirm with `sudo sshd -T | grep -Ei 'passwordauth|kbdinter|
  # permitroot|allowusers'` after the first switch. Add your public key with
  # users.users.<you>.openssh.authorizedKeys.keys in the host file, or put it
  # in ~/.ssh/authorized_keys on the Mac, before you rely on this.
  services.openssh = {
    enable = true;
    extraConfig = ''
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
      AllowUsers ${user}
    '';
  };

  # Tailscale's open-source tailscaled as a LaunchDaemon: up at boot without a
  # login, and the only macOS variant that can be a Tailscale SSH server.
  # Don't also install the App Store or standalone Tailscale app on this Mac.
  # First run, once: `sudo tailscale up --ssh` (or without --ssh).
  services.tailscale.enable = true;

  # ── Updates ──
  system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;

  # ── Login window ──
  # No user picture list on the login window: type the name.
  system.defaults.loginwindow.SHOWFULLNAME = true;
}
