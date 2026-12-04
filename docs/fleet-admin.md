# fleet-admin: admin API access without browser control

`fa` is a small broker that holds admin API tokens for the personal infra and
lets an agent use them only through a fixed list of ops. It runs on your Mac
for now; the homelab VM (`hosts/fleet-admin`) is its later home, and moving
is a change of host, not of config.

- `modules/shared/fleet-admin/`: `fa.py` (broker and client, stdlib Python),
  its tests, the op list (`ops.nix`), shared options and the agent's rules.
- `modules/darwin/fleet-admin.nix`: the Mac setup, on in `hosts/macbook-pro`.
- `modules/nixos/fleet-admin.nix` + `hosts/fleet-admin/`: the VM setup.
- Phase 1 is read-only: Cloudflare, Tailscale, Slack, GitHub, DigitalOcean
  and Proxmox. Writes and approvals come later, each as new ops you review.

## Ground rules

- Admin stays home. No admin token, admin agent or approval on a cloud host.
  Cloud agents can only file requests (Slack #fleet-queue); the person at the
  box decides.
- Tokens never go in this repo, the vault, chat or notes, not even encrypted.
- This repo is public. Site details (account ids, zone names, GitHub owners,
  Proxmox address) live only in the site file on the box.
- The agent runs as its own user (`fleetagent`) and never sees a token. The
  daemon runs as another user and holds them. Your own user isn't a client,
  so your everyday sessions can't call `fa`. They can still reach root (sudo,
  and on the Mac the nix daemon while you're in `trusted-users`), so the
  boundary keeps tokens from the agent, not from your own account.
- The policy (which ops run) is part of the system config, so the agent can't
  widen it; changing it is a rebuild you run.

## Who holds what

| | Mac (now) | VM (later) |
|---|---|---|
| Daemon user | `_fleetadmin` (hidden role user, launchd) | `fleet-admin` (systemd) |
| Agent user | `fleetagent` (hidden, no admin; start with `sudo -iu fleetagent`) | `fleetagent` (SSH over tailnet only, with a key of its own) |
| Tokens | files `fa-*` in `/var/db/fleet-admin/credentials`, 0600, owned by `_fleetadmin`, inside FileVault | `/etc/credstore.encrypted/fa-*`, sealed to the vTPM |
| Site file | `/var/db/fleet-admin/site.json` | `/etc/fleet-admin/site.json` |
| Socket | `/var/db/fleet-admin/run/fa.sock` (dir group `fa-clients`) | `/run/fleet-admin/fa.sock` |
| Audit | `/var/log/fleet-admin/audit.jsonl` (`chflags sappnd`) + `fa.log` | same path (`chattr +a`) + journal |

Why a separate user on the Mac rather than your login Keychain: every agent on
the Mac runs as you, so anything that can run `security find-generic-password`
as you is one click-through prompt from a token. Files owned by a role user
sit behind the OS user boundary instead (reading them takes your password or
Touch ID), and they're the same layout systemd hands the daemon on the VM.

Site file shape (keep only the sections you use):

```json
{
  "cloudflare": { "account_id": "<account id>", "zones": ["<zone name>"] },
  "tailscale": { "tailnet": "-" },
  "github": { "owners": ["<your user or org>"] },
  "proxmox": { "url": "https://<pve host>:8006", "ca_file": "<path to pve-root-ca.pem>" }
}
```

`cloudflare.dns` only resolves listed zones and GitHub repo ops only run for
listed owners. `"tailnet": "-"` means the OAuth client's own tailnet.

## Tokens (each one is yours to make; read scopes only)

| Credential file | What to make |
|---|---|
| `fa-cf-read` | Cloudflare account-owned API token, Read on: Zone, DNS, Workers Scripts, Access: Apps and Policies, Access: Service Tokens, account audit logs. Limit it to your zones. |
| `fa-ts-client-id`, `fa-ts-client-secret` | Tailscale OAuth client, scopes `devices:core:read`, `policy_file:read`, `logs:configuration:read`. |
| `fa-slack-read` | Bot token of a new "Fleet Admin" Slack app in the fleet workspace, bot scopes `team:read`, `users:read`, `channels:read`, `groups:read`. |
| `fa-gh-read` | GitHub fine-grained token, read-only: Metadata, Administration, Webhooks, Secrets (names only), on the repos you choose. |
| `fa-do-read` (optional) | DigitalOcean token with custom read scopes: account, droplet, snapshot. |
| `fa-pve` (optional) | Proxmox user `fleet-admin@pve` with PVEAuditor on `/` and an API token for it; store it as `fleet-admin@pve!fa=<secret>`. |

A missing credential just makes that provider's ops answer "not loaded".

## Mac setup (now)

1. **Check the ids are free** (the module uses uid/gid 450 and 451):
   `dscl . -list /Users UniqueID | awk '$2==450||$2==451'` and
   `dscl . -list /Groups PrimaryGroupID | awk '$2==450||$2==451'` should print
   nothing. Otherwise set `services.fleetAdmin.ids`. Check FileVault is on:
   `fdesetup status`.

2. **Rebuild** after review and merge: `bash apps/build-switch-darwin`. That
   creates `_fleetadmin`, `fleetagent` and `fa-clients`, the directories, the
   append-only audit file and the launchd daemon.

3. **Write the site file**:

   ```sh
   sudo vi /var/db/fleet-admin/site.json
   sudo chown root:_fleetadmin /var/db/fleet-admin/site.json
   sudo chmod 0640 /var/db/fleet-admin/site.json
   ```

4. **Store each token** at a hidden prompt, so it stays out of shell history:

   ```sh
   read -rs "T?token: " && printf %s "$T" | \
     sudo -u _fleetadmin sh -c 'umask 077; cat > /var/db/fleet-admin/credentials/fa-cf-read'
   unset T
   ```

   (That's zsh's `read`; in bash use `read -rs -p "token: " T`.) Repeat per
   name, then `sudo launchctl kickstart -k system/org.nixos.fleet-admin`.
   Optionally keep them out of backups:
   `sudo tmutil addexclusion -p /var/db/fleet-admin/credentials`.

5. **Start the agent**: `sudo -iu fleetagent`, then `fa fa.status` (lists the
   credential names it loaded, never values) and `claude`. It reads
   `~/.claude/CLAUDE.md`, which points at the box's rules
   (`/etc/fleet-admin/AGENT.md`). `sudo` gives it its own pseudo-terminal
   (`use_pty`), so it can't type into your shell. Untested: Claude Code keeps
   its sign-in in the macOS Keychain, and a user with no GUI login may not
   have one; if sign-in won't stick, use `claude setup-token`.

## Using fa

```sh
fa fa.ops                              # every op, what it does, its tier
fa fa.status                           # which credentials and site keys loaded
fa cloudflare.dns <zone> -p per_page=100
fa tailscale.devices
fa slack.channels -p types=public_channel,private_channel -p limit=200
fa github.hooks <owner> <repo>
fa fa.audit -p lines=50
```

Tiers: `auto` runs and logs, `ask` is refused until approvals exist, `never`
and anything unlisted is refused. Override per op in the host config:

```nix
services.fleetAdmin.policy = { "github.secrets" = "never"; /* … */ };
```

(Setting `policy` replaces the default map, so list every op you want.)

## Moving to the homelab VM (later)

The install and deploy commands build an x86_64-linux system. Run them from
the ThinkPad, or from the Mac with `--build-on remote` (nixos-anywhere) and
`--build-host <you>@fleet-admin` (nixos-rebuild) so the VM builds itself.

1. **Make the VM in Proxmox.** Machine q35, BIOS OVMF (UEFI) with an EFI disk
   and *Pre-Enroll keys unticked* (systemd-boot isn't signed), Add TPM State
   v2.0, VirtIO SCSI single, one 32 GB disk (`/dev/sda`; with VirtIO Block
   it's `/dev/vda`, change `disko.nix`), 2 vCPU, 4 GB RAM, a VirtIO NIC on
   the LAN bridge. Boot the NixOS 25.11 minimal ISO and set a temporary root
   password in the console with `passwd`.

2. **Install**, with your sudo password hash passed in so it never goes in
   this repo:

   ```sh
   mkdir -p /tmp/fa-extra/etc/fleet-admin && chmod 700 /tmp/fa-extra
   nix run nixpkgs#mkpasswd -- -m yescrypt > /tmp/fa-extra/etc/fleet-admin/owner-password.hash
   nix run github:nix-community/nixos-anywhere -- \
     --flake .#fleet-admin \
     --extra-files /tmp/fa-extra \
     --generate-hardware-config nixos-generate-config ./hosts/fleet-admin/hardware-configuration.nix \
     root@<vm-lan-ip>
   rm -rf /tmp/fa-extra
   ```

   Commit the generated `hardware-configuration.nix`. Sudo on this box asks
   for that password, unlike your other hosts.

3. **Join the tailnet**: `ssh <you>@<vm-lan-ip>`, `sudo tailscale up`.
   Tailscale SSH stays off. Optional: Tailnet Lock (`tailscale lock`).

4. **Agent key and closing LAN SSH**: make a key just for the agent
   (`ssh-keygen -t ed25519 -f ~/.ssh/fleetagent`; a hardware-backed
   `-t ed25519-sk` is better), put its public half in `agentAuthorizedKeys`,
   set `lanSshForSetup = false` in `hosts/fleet-admin/default.nix` and deploy
   over the tailnet:

   ```sh
   nixos-rebuild switch --flake .#fleet-admin --target-host <you>@fleet-admin --sudo --ask-sudo-password
   ```

   The VM never pulls its own config (the module refuses
   `system.autoUpgrade`), because every agent shares the GitHub login.

5. **Site file**: write `/etc/fleet-admin/site.json` (root:fleet-admin 0640).

6. **Tokens**: make fresh ones for the VM rather than copying the Mac's, then
   seal each to the vTPM:

   ```sh
   read -rs -p "token: " T && printf %s "$T" | \
     sudo systemd-creds encrypt --with-key=host+tpm2 --name=fa-cf-read - /etc/credstore.encrypted/fa-cf-read
   unset T
   ```

   Then `sudo systemctl restart fleet-admin` and `fa fa.status`.

7. **Optional, audit off-box**: run `systemd-journal-remote` on the Proxmox
   host on its tailnet address and set `services.fleetAdmin.auditUploadUrl`.

8. **Agent**: `ssh -i ~/.ssh/fleetagent fleetagent@fleet-admin`, then `claude`.

9. **Retire the Mac copy**: revoke the Mac's tokens at each provider, set
   `services.fleetAdmin.enable = false` on the Mac and rebuild, then clean up:

   ```sh
   sudo rm -rf /var/db/fleet-admin
   sudo chflags nosappnd /var/log/fleet-admin/audit.jsonl && sudo rm -rf /var/log/fleet-admin
   sudo dscl . -delete /Users/fleetagent && sudo rm -rf /Users/fleetagent
   sudo dscl . -delete /Users/_fleetadmin
   sudo dscl . -delete /Groups/fa-clients && sudo dscl . -delete /Groups/_fleetadmin
   ```

## Adding an op

1. Add it to `OPS` in `fa.py` (provider, path, allowed args and params), to
   `ops.nix`, and a test in `test_fa.py`.
2. New write ops start at `ask`, which refuses until approvals are built.
3. `nix build .#checks.x86_64-linux.fleet-admin-fa` (or `aarch64-darwin`)
   runs the tests.
4. Review, merge, rebuild yourself.

## Troubleshooting

- Mac: `/var/log/fleet-admin/fa.log`. VM: `journalctl -u fleet-admin`.
- `fa fa.status` names a missing credential or site key.
- "can't reach the broker": you're not `fleetagent` (or not in `fa-clients`).
- The audit file is append-only, so it isn't rotated. To start a fresh one,
  clear the flag (`sudo chflags nosappnd` on the Mac, `sudo chattr -a` on the
  VM), move it aside and restart the daemon. On the Mac, rebuild afterwards
  (or `sudo chflags sappnd` the new file), since only activation sets the
  flag; on the VM the restart sets it.
