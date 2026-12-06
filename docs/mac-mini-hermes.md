# Mac mini: a dedicated box for Hermes Agent

The `mac-mini` host is an always-on Mac whose job is running
[Hermes Agent](https://github.com/NousResearch/hermes-agent)'s messaging
gateway. Once it's set up, Hermes starts at boot without anyone logging in,
comes back if it crashes, and picks up config changes on the next rebuild.

| What | Where |
|---|---|
| Host (names, your user, what's on) | `hosts/mac-mini/default.nix` |
| Never sleep, restart after power loss, SSH, Tailscale | `modules/darwin/server.nix` |
| Hermes user, settings, boot-time service | `modules/darwin/hermes.nix` |
| Shared Mac base (also on the MacBook) | `modules/darwin/core.nix` |
| MacBook-only desktop settings and apps | `modules/darwin/workstation.nix` |

## How Hermes runs

- A hidden `hermes` user (uid 452, its own group, no admin, no password) owns
  everything Hermes keeps: `~/.hermes` (config, memory, skills, sessions) and
  `~/hermes-work`, the only place its file tools may write
  (`HERMES_WRITE_SAFE_ROOT`, plus `~/.hermes/skills` so it can save skills).
- Hermes's own Home Manager module writes its files. Its built-in service is a
  LaunchAgent, which only runs while that user is logged in, so it's turned
  off. A LaunchDaemon (`org.nixos.hermes-gateway`) runs the same command as
  `hermes` from boot instead.
- Settings live in `modules/darwin/hermes.nix`, not `hermes config set`: every
  switch rewrites `~/.hermes/config.yaml` and `~/.hermes/.env`, and restarts
  the gateway only if either changed.
- Secrets live only on the Mac, in `/Users/hermes/.config/hermes/secrets.env`
  (0600). The first switch writes a commented template there.
- Settings from the trial plan: Codex sign-in as the main model, Meta's
  `muse-spark-1.3` as fallback and for background jobs, Telegram answers only
  your account, approvals `smart`, cron and unattended commands denied, agents
  can't schedule their own cron jobs, and `git push`, `sudo` and piping curl
  into a shell are always refused.

## Set up a fresh Mac mini

1. **macOS setup.** Make your admin account with the same short name as
   `user` in `flake.nix`. Turn FileVault on (see the trade-off below). Install
   any pending macOS update now; the box won't install them by itself later.
2. **Get the repo and run the bootstrap.** It installs the Command Line Tools,
   Nix and Homebrew, then does the first switch (sudo asks for your password).

   ```
   xcode-select --install   # wait for it to finish
   git clone https://github.com/jvall0228/nix-config.git ~/nix-config
   cd ~/nix-config
   git checkout mac-mini-hermes   # only until this branch is merged
   bash apps/bootstrap-darwin mac-mini
   ```

   If the first switch stops on "Unexpected files in /etc", move the ones it
   names aside (usually these two) and run the last line again:

   ```
   sudo mv /etc/zshrc /etc/zshrc.before-nix-darwin
   sudo mv /etc/bashrc /etc/bashrc.before-nix-darwin
   ```

   Later rebuilds: `bash apps/build-switch-darwin`.
3. **Tailscale.** `sudo tailscale up --ssh`, open the link it prints and sign
   in. In the Tailscale admin console, turn off key expiry for this machine so
   it doesn't drop off the tailnet in six months.
4. **SSH key.** Put your public key in `~/.ssh/authorized_keys` on the mini,
   or in `openssh.authorizedKeys.keys` in `hosts/mac-mini/default.nix`.
   Password logins are off, and only your user may log in. Tailscale SSH works
   without a key.
5. **Secrets.** Fill in the three lines, then rebuild to apply them:

   ```
   sudo -u hermes vi /Users/hermes/.config/hermes/secrets.env
   bash ~/nix-config/apps/build-switch-darwin
   ```

   - `TELEGRAM_BOT_TOKEN`: from @BotFather.
   - `TELEGRAM_ALLOWED_USERS`: your numeric Telegram user ID.
   - `MODEL_API_KEY`: the Meta key. Set a monthly spend cap on Meta's side
     before you paste it in.
6. **Codex sign-in.** Hermes prints a code and a link; finish on any device.

   ```
   sudo -iu hermes hermes auth add openai-codex
   sudo launchctl kickstart -k system/org.nixos.hermes-gateway
   ```
7. **Check it.** Then send the bot a test message.

   ```
   sudo launchctl print system/org.nixos.hermes-gateway | grep -E 'state|pid|last exit'
   sudo tail -n 50 /var/log/hermes/gateway.log /var/log/hermes/gateway.err.log
   sudo -iu hermes hermes config            # the settings Hermes actually loaded
   pmset -g | grep -E ' sleep|autorestart'  # sleep 0, autorestart 1
   sudo sshd -T | grep -Ei 'passwordauthentication|kbdinteractive|permitrootlogin|allowusers'
   tailscale status
   ```
8. **Day-0 baseline** for the trial, so every change Hermes makes to itself
   shows as a diff:

   ```
   sudo -iu hermes sh -c 'for d in ~/.hermes/memories ~/.hermes/skills; do
     mkdir -p "$d" && cd "$d" && git init -q && git add -A &&
     git -c user.name=hermes -c user.email=hermes@localhost commit -qm "day 0" --allow-empty; done'
   ```

## FileVault: the one real trade-off

With FileVault on, a reboot after a power cut stops at the disk-unlock screen
until someone types your password at the Mac (or over a KVM). Hermes stays down
until then. Planned reboots skip that with `sudo fdesetup authrestart`.

With FileVault off, the mini comes all the way back by itself, but anyone who
takes the disk can read the Telegram token, the Meta key and the Codex sign-in.
The config works either way; it's a setting in System Settings, not in Nix.

## Day to day

- **Restart Hermes:** `sudo launchctl kickstart -k system/org.nixos.hermes-gateway`.
  `hermes gateway install/start/stop/restart` manage Hermes's own LaunchAgent,
  which isn't used here.
- **Change a setting:** edit `modules/darwin/hermes.nix`, rebuild.
- **Upgrade Hermes:** change the tag in the `hermes-agent` input in
  `flake.nix`, run `nix flake update hermes-agent`, rebuild. Read the release
  notes first; config keys do move between versions.
- **Stop it for a while:** `sudo launchctl bootout system/org.nixos.hermes-gateway`
  (the next rebuild or reboot starts it again; set
  `services.hermesGateway.enable = false` to keep it off).

## Room for later (not built)

- **Event router:** its local receivers (Hermes's webhook platform on
  `127.0.0.1:8644`, agy, the Claude CLI) would run here, loopback only.
- **Fleet admin sandbox:** import `modules/darwin/fleet-admin.nix` in the
  `mac-mini` block of `flake.nix` and enable it. Its uids (450/451) are kept
  free; hermes is 452.

## What wasn't checked before merging

The config was evaluated from Linux, which proves it's consistent but builds
and runs nothing. These need the Mac:

- Hermes builds on aarch64-darwin. Upstream has no binary cache, so the first
  switch compiles its Python dependencies.
- Home Manager activates cleanly for `hermes`, a user that never logs in.
- The daemon starts and stays up, writes its logs, and the restart-on-change
  hook fires.
- `pmset` shows the sleep and auto-restart settings took.
- `sudo sshd -T` shows password logins off (Apple's own sshd drop-in must not
  win over ours).
- The macOS firewall lets Tailscale connect directly instead of relaying.
- Nothing Hermes needs at runtime wants the login keychain, which a daemon
  doesn't have.
