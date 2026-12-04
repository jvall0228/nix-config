"""fa: fleet-admin broker for the homelab admin box.

One file, two roles:

  fa serve              the daemon. Runs as the `fleet-admin` system user,
                        holds provider tokens (systemd credentials), checks
                        every request against the policy file, calls the
                        provider API and writes an audit line.
  fa <op> [args]        the client. Run by the agent user (or you). Sends the
                        request over a Unix socket and prints the JSON result.
                        It never sees a token.

Phase 1 ships read-only ops only. The op list is fixed in code (OPS below);
the policy file only decides each op's tier: auto (run and log), ask (refuse
until approvals exist), never (refuse). Unknown ops are refused.

Site-specific values (Cloudflare account id, zone names, GitHub owners,
Proxmox URL) live in a local JSON file on the box, not in Git. See
docs/fleet-admin.md.

Runs on NixOS (systemd socket activation, systemd credentials) and on macOS
(launchd daemon under a hidden role user, token files it alone can read).
The daemon reads tokens from $CREDENTIALS_DIRECTORY either way.

Stdlib only, so the box needs nothing beyond python3.
"""

import argparse
import collections
import datetime
import json
import os
import pwd
import re
import socket
import socketserver
import ssl
import struct
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

IS_MAC = sys.platform == "darwin"

DEFAULT_SOCKET = "/var/db/fleet-admin/run/fa.sock" if IS_MAC else "/run/fleet-admin/fa.sock"
DEFAULT_POLICY = "/etc/fleet-admin/policy.json"
DEFAULT_SITE = "/var/db/fleet-admin/site.json" if IS_MAC else "/etc/fleet-admin/site.json"
DEFAULT_AUDIT = "/var/log/fleet-admin/audit.jsonl"

MAX_REQUEST_BYTES = 64 * 1024
MAX_RESPONSE_BYTES = 5 * 1024 * 1024
HTTP_TIMEOUT = 30
CLIENT_TIMEOUT = 30  # seconds a client may take to send its request
REDACTED = "[redacted]"

# Values a caller can pass: ids, names, dates, page numbers, comma lists. No
# slashes, spaces, quotes or URL syntax, so nothing can reshape a request path.
SAFE_VALUE = re.compile(r"^[A-Za-z0-9._:@+,-]{1,128}$")
SAFE_KEY = re.compile(r"^[a-z_][a-z0-9_.]{0,63}$")
# Pagination cursors (Slack) are base64, so they may also hold / and =.
# They only ever go into the query string, which is percent-encoded.
CURSOR_PARAMS = {"cursor"}
CURSOR_VALUE = re.compile(r"^[A-Za-z0-9+/=_-]{1,512}$")


class FaError(Exception):
    """A refusal or failure that is safe to show the caller."""

    def __init__(self, message, status=400):
        super().__init__(message)
        self.status = status


# ── Ops ──────────────────────────────────────────────────────────────────────
#
# Each op is a fixed provider call. `path` may use {placeholders}; values come
# from the site file (site.<key>) or from caller args listed in `args`.
# `params` lists the query parameters a caller may set.

OPS = {
    # Cloudflare (account-owned read token, credential fa-cf-read)
    "cloudflare.verify": {
        "provider": "cloudflare", "path": "/accounts/{site.account_id}/tokens/verify",
        "about": "Check that the read token is valid and when it expires.",
    },
    "cloudflare.zones": {
        "provider": "cloudflare", "path": "/zones",
        "fixed_params": {"account.id": "{site.account_id}"},
        "params": ["page", "per_page", "name"],
        "about": "List zones in the account.",
    },
    "cloudflare.dns": {
        "provider": "cloudflare", "path": "/zones/{zone_id}/dns_records",
        "args": ["zone"], "params": ["page", "per_page", "type", "name"],
        "about": "List DNS records for one zone named in the site file.",
    },
    "cloudflare.workers": {
        "provider": "cloudflare", "path": "/accounts/{site.account_id}/workers/scripts",
        "about": "List Workers scripts.",
    },
    "cloudflare.access-apps": {
        "provider": "cloudflare", "path": "/accounts/{site.account_id}/access/apps",
        "params": ["page", "per_page"],
        "about": "List Zero Trust Access applications.",
    },
    "cloudflare.service-tokens": {
        "provider": "cloudflare", "path": "/accounts/{site.account_id}/access/service_tokens",
        "params": ["page", "per_page"],
        "about": "List Access service tokens (names, ids, expiry; never secrets).",
    },
    "cloudflare.audit": {
        "provider": "cloudflare", "path": "/accounts/{site.account_id}/audit_logs",
        "params": ["since", "before", "page", "per_page", "direction"],
        "about": "Read the account audit log.",
    },
    # Tailscale (OAuth client, credentials fa-ts-client-id / fa-ts-client-secret)
    "tailscale.devices": {
        "provider": "tailscale", "path": "/tailnet/{site.tailnet}/devices",
        "about": "List devices on the tailnet.",
    },
    "tailscale.policy": {
        "provider": "tailscale", "path": "/tailnet/{site.tailnet}/acl",
        "about": "Read the tailnet policy file.",
    },
    "tailscale.config-log": {
        "provider": "tailscale", "path": "/tailnet/{site.tailnet}/logging/configuration",
        "params": ["start", "end"],
        "about": "Read the configuration audit log (start and end are RFC 3339).",
    },
    # DigitalOcean (custom-scoped read token, credential fa-do-read)
    "digitalocean.account": {
        "provider": "digitalocean", "path": "/account",
        "about": "Show the account the token belongs to.",
    },
    "digitalocean.droplets": {
        "provider": "digitalocean", "path": "/droplets",
        "params": ["page", "per_page"],
        "about": "List droplets.",
    },
    "digitalocean.snapshots": {
        "provider": "digitalocean", "path": "/snapshots",
        "params": ["page", "per_page"],
        "about": "List snapshots.",
    },
    # Proxmox (privilege-separated API token, credential fa-pve)
    "proxmox.version": {
        "provider": "proxmox", "path": "/version",
        "about": "Show the Proxmox version.",
    },
    "proxmox.resources": {
        "provider": "proxmox", "path": "/cluster/resources",
        "params": ["type"],
        "about": "List cluster resources the token can see.",
    },
    # Slack (bot token of a Fleet Admin app, credential fa-slack-read;
    # scopes team:read, users:read, channels:read, groups:read)
    "slack.auth": {
        "provider": "slack", "path": "/auth.test",
        "about": "Show which workspace and app the token belongs to.",
    },
    "slack.team": {
        "provider": "slack", "path": "/team.info",
        "about": "Show workspace info.",
    },
    "slack.users": {
        "provider": "slack", "path": "/users.list",
        "params": ["limit", "cursor"],
        "about": "List members, bots and their account types.",
    },
    "slack.channels": {
        "provider": "slack", "path": "/conversations.list",
        "params": ["types", "limit", "cursor", "exclude_archived"],
        "about": "List channels (types e.g. public_channel,private_channel).",
    },
    # GitHub (fine-grained read-only token, credential fa-gh-read; repo ops
    # only for owners listed in the site file)
    "github.user": {
        "provider": "github", "path": "/user",
        "about": "Show which account the token belongs to.",
    },
    "github.repos": {
        "provider": "github", "path": "/user/repos",
        "params": ["page", "per_page", "visibility", "affiliation", "sort"],
        "about": "List repositories the token can see.",
    },
    "github.collaborators": {
        "provider": "github", "path": "/repos/{owner}/{repo}/collaborators",
        "args": ["owner", "repo"], "params": ["page", "per_page"],
        "about": "List who has access to a repo, with their permission.",
    },
    "github.hooks": {
        "provider": "github", "path": "/repos/{owner}/{repo}/hooks",
        "args": ["owner", "repo"],
        "about": "List a repo's webhooks.",
    },
    "github.deploy-keys": {
        "provider": "github", "path": "/repos/{owner}/{repo}/keys",
        "args": ["owner", "repo"],
        "about": "List a repo's deploy keys.",
    },
    "github.secrets": {
        "provider": "github", "path": "/repos/{owner}/{repo}/actions/secrets",
        "args": ["owner", "repo"],
        "about": "List a repo's Actions secret names (GitHub never returns values).",
    },
    # Local ops answered by the daemon itself
    "fa.ops": {"provider": "local", "about": "List ops and their tiers."},
    "fa.status": {"provider": "local", "about": "Show which credentials and site keys are loaded (names only)."},
    "fa.audit": {"provider": "local", "params": ["lines"], "about": "Show the last audit lines (default 20, max 200)."},
}

PROVIDERS = {
    "cloudflare": {"base": "https://api.cloudflare.com/client/v4", "site": "cloudflare",
                   "creds": ["fa-cf-read"]},
    "tailscale": {"base": "https://api.tailscale.com/api/v2", "site": "tailscale",
                  "creds": ["fa-ts-client-id", "fa-ts-client-secret"]},
    "digitalocean": {"base": "https://api.digitalocean.com/v2", "site": None,
                     "creds": ["fa-do-read"]},
    "proxmox": {"base": None, "site": "proxmox", "creds": ["fa-pve"]},
    "slack": {"base": "https://slack.com/api", "site": None, "creds": ["fa-slack-read"]},
    "github": {"base": "https://api.github.com", "site": "github", "creds": ["fa-gh-read"]},
}

TIERS = ("auto", "ask", "never")


# ── Pure helpers (unit-tested) ───────────────────────────────────────────────

def load_policy(path):
    with open(path, encoding="utf-8") as f:
        policy = json.load(f)
    if policy.get("version") != 1:
        raise ValueError("policy version must be 1")
    default = policy.get("default", "never")
    if default not in TIERS:
        raise ValueError(f"bad default tier: {default}")
    ops = policy.get("ops", {})
    for name, tier in ops.items():
        if tier not in TIERS:
            raise ValueError(f"bad tier for {name}: {tier}")
        if name not in OPS:
            raise ValueError(f"policy names an unknown op: {name}")
    return {"default": default, "ops": dict(ops)}


def tier_for(policy, op):
    if op not in OPS:
        return "never"
    return policy["ops"].get(op, policy["default"])


def check_value(label, value, pattern=SAFE_VALUE):
    # fullmatch: no trailing newline. Dot-only values (".", "..") would read
    # as path navigation, so they're refused too.
    if not isinstance(value, str) or not pattern.fullmatch(value) or set(value) == {"."}:
        raise FaError(f"{label} has characters fa doesn't accept")
    return value


def validate_request(req):
    """Return (op, args, params) or raise FaError. Never trusts the caller."""
    if not isinstance(req, dict):
        raise FaError("request must be a JSON object")
    op = req.get("op")
    if not isinstance(op, str) or op not in OPS:
        raise FaError(f"unknown op: {op!r}", 404)
    spec = OPS[op]
    args = req.get("args") or {}
    params = req.get("params") or {}
    if not isinstance(args, dict) or not isinstance(params, dict):
        raise FaError("args and params must be objects")
    allowed_args = set(spec.get("args", []))
    allowed_params = set(spec.get("params", []))
    for key in args:
        if key not in allowed_args:
            raise FaError(f"{op} takes no argument {key!r}")
    for key in allowed_args:
        if key not in args:
            raise FaError(f"{op} needs argument {key!r}")
    for key in params:
        if not SAFE_KEY.fullmatch(str(key)) or key not in allowed_params:
            raise FaError(f"{op} takes no parameter {key!r}")
    clean_args = {k: check_value(k, v) for k, v in args.items()}
    clean_params = {k: check_value(k, v, CURSOR_VALUE if k in CURSOR_PARAMS else SAFE_VALUE)
                    for k, v in params.items()}
    return op, clean_args, clean_params


def fill(template, values, quote=True):
    """Fill {name} placeholders with checked values. Path segments are
    percent-encoded; query values are left raw for urlencode to encode once."""
    def sub(match):
        key = match.group(1)
        if key not in values:
            raise FaError(f"missing value for {key} (check the site file)", 500)
        value = check_value(key, values[key])
        return urllib.parse.quote(value, safe="") if quote else value
    return re.sub(r"\{([a-z_.]+)\}", sub, template)


class _RefuseRedirects(urllib.request.HTTPRedirectHandler):
    """urllib copies the Authorization header onto a redirect, even to another
    host. Returning None turns every 3xx into an HTTPError instead."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def build_opener(context=None):
    handlers = [_RefuseRedirects()]
    if context is not None:
        handlers.append(urllib.request.HTTPSHandler(context=context))
    return urllib.request.build_opener(*handlers)


NO_REDIRECTS = build_opener()


def mask_hook_urls(data):
    """Webhook URLs (Slack, Discord) carry their secret in the path or query,
    so the agent only sees scheme and host."""
    if not isinstance(data, list):
        return data
    for hook in data:
        config = hook.get("config") if isinstance(hook, dict) else None
        if isinstance(config, dict) and isinstance(config.get("url"), str):
            parts = urllib.parse.urlsplit(config["url"])
            config["url"] = f"{parts.scheme}://{parts.netloc}/{REDACTED}" if parts.netloc else REDACTED
    return data


def redact(text, secrets):
    for secret in sorted((s for s in secrets if s and len(s) >= 8), key=len, reverse=True):
        text = text.replace(secret, REDACTED)
    return text


# ── Daemon ───────────────────────────────────────────────────────────────────

class Broker:
    def __init__(self, policy_path, site_path, audit_path, creds_dir):
        self.policy = load_policy(policy_path)
        self.site = self._load_site(site_path)
        self.audit_path = audit_path
        self.creds = self._load_creds(creds_dir)
        self.lock = threading.Lock()
        self.ts_token = None  # (access_token, expires_at)
        self.derived = set()

    @staticmethod
    def _load_site(path):
        try:
            with open(path, encoding="utf-8") as f:
                site = json.load(f)
        except FileNotFoundError:
            return {}
        if not isinstance(site, dict):
            raise ValueError("site file must be a JSON object")
        for section, key in (("cloudflare", "zones"), ("github", "owners")):
            value = site.get(section, {}).get(key) if isinstance(site.get(section), dict) else None
            if value is not None and not (isinstance(value, list) and all(isinstance(v, str) for v in value)):
                raise ValueError(f"{section}.{key} in the site file must be a list of names")
        return site

    @staticmethod
    def _load_creds(creds_dir):
        creds = {}
        if not creds_dir or not os.path.isdir(creds_dir):
            return creds
        for name in sorted(os.listdir(creds_dir)):
            if not name.startswith("fa-"):
                continue
            with open(os.path.join(creds_dir, name), encoding="utf-8") as f:
                value = f.read().strip()
            if value:
                creds[name] = value
        return creds

    def secrets(self):
        with self.lock:
            return set(self.creds.values()) | set(self.derived)

    # Audit lines go to the append-only file and to the journal (stderr), so
    # journal upload can carry them off the box.
    def audit(self, entry):
        entry = {"ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), **entry}
        line = redact(json.dumps(entry, sort_keys=True), self.secrets())
        with self.lock:
            with open(self.audit_path, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        print("AUDIT " + line, file=sys.stderr, flush=True)

    def handle(self, req, caller):
        started = time.monotonic()
        entry = {"caller": caller, "op": req.get("op") if isinstance(req, dict) else None}
        try:
            op, args, params = validate_request(req)
            entry.update(op=op, args=args, params=params)
            tier = tier_for(self.policy, op)
            entry["tier"] = tier
            if tier == "never":
                raise FaError(f"{op} is not allowed on this box", 403)
            if tier == "ask":
                raise FaError(f"{op} needs your approval, and approvals aren't built yet", 403)
            status, data = self.run(op, args, params)
            entry.update(result="ok", status=status)
            return {"ok": True, "status": status, "data": data}
        except FaError as e:
            entry.update(result="refused" if e.status in (400, 403, 404) else "error", status=e.status, error=str(e))
            return {"ok": False, "status": e.status, "error": str(e)}
        except Exception as e:  # never leak a traceback with secrets in it
            entry.update(result="error", status=500, error=type(e).__name__)
            return {"ok": False, "status": 500, "error": f"internal error ({type(e).__name__})"}
        finally:
            entry["ms"] = int((time.monotonic() - started) * 1000)
            self.audit(entry)

    def run(self, op, args, params):
        spec = OPS[op]
        provider = spec["provider"]
        if provider == "local":
            return 200, self.local(op, params)
        pconf = PROVIDERS[provider]
        missing = [c for c in pconf["creds"] if c not in self.creds]
        if missing:
            raise FaError(f"{provider} credentials not loaded: {', '.join(missing)}", 503)
        site = self.site.get(pconf["site"], {}) if pconf["site"] else {}
        values = {f"site.{k}": v for k, v in site.items() if isinstance(v, str)}
        values.update(args)
        if provider == "tailscale":
            values.setdefault("site.tailnet", "-")
        if op == "cloudflare.dns":
            values["zone_id"] = self.cloudflare_zone_id(args["zone"], site)
        if provider == "github" and "owner" in args:
            owners = site.get("owners", [])
            if args["owner"] not in owners:
                raise FaError(f"{args['owner']} isn't in github.owners in the site file", 403)
        path = fill(spec["path"], values)
        query = {k: fill(v, values, quote=False) for k, v in spec.get("fixed_params", {}).items()}
        query.update(params)
        status, data = self.http(provider, site, path, query)
        if op == "github.hooks":
            data = mask_hook_urls(data)
        return status, data

    def local(self, op, params):
        if op == "fa.ops":
            return [{"op": name, "tier": tier_for(self.policy, name), "about": spec.get("about", "")}
                    for name, spec in sorted(OPS.items())]
        if op == "fa.status":
            return {
                "credentials": sorted(self.creds),
                "site": {k: sorted(v) if isinstance(v, dict) else "set" for k, v in self.site.items()},
                "policy_default": self.policy["default"],
            }
        if op == "fa.audit":
            n = int(params.get("lines", "20")) if params.get("lines", "20").isdigit() else 20
            n = max(1, min(n, 200))
            try:
                with open(self.audit_path, encoding="utf-8") as f:
                    tail = collections.deque(f, maxlen=n)
            except FileNotFoundError:
                return []
            return [json.loads(line) for line in tail if line.strip()]
        raise FaError(f"no local handler for {op}", 500)

    def cloudflare_zone_id(self, zone, site):
        allowed = site.get("zones", [])
        if zone not in allowed:
            raise FaError(f"zone {zone!r} isn't in the site file's cloudflare.zones", 403)
        status, data = self.http("cloudflare", site, "/zones", {"name": zone, "account.id": site.get("account_id", "")})
        result = data.get("result") if isinstance(data, dict) else None
        if not result:
            raise FaError(f"zone {zone!r} not found for this token", 404)
        return result[0]["id"]

    def auth_header(self, provider):
        if provider == "cloudflare":
            return "Bearer " + self.creds["fa-cf-read"]
        if provider == "digitalocean":
            return "Bearer " + self.creds["fa-do-read"]
        if provider == "slack":
            return "Bearer " + self.creds["fa-slack-read"]
        if provider == "github":
            return "Bearer " + self.creds["fa-gh-read"]
        if provider == "proxmox":
            return "PVEAPIToken=" + self.creds["fa-pve"]
        if provider == "tailscale":
            return "Bearer " + self.tailscale_token()
        raise FaError(f"no auth for {provider}", 500)

    def tailscale_token(self):
        with self.lock:
            if self.ts_token and self.ts_token[1] > time.time() + 60:
                return self.ts_token[0]
        body = urllib.parse.urlencode({
            "client_id": self.creds["fa-ts-client-id"],
            "client_secret": self.creds["fa-ts-client-secret"],
        }).encode()
        req = urllib.request.Request(PROVIDERS["tailscale"]["base"] + "/oauth/token", data=body, method="POST")
        with NO_REDIRECTS.open(req, timeout=HTTP_TIMEOUT) as resp:
            data = json.loads(resp.read(MAX_RESPONSE_BYTES))
        token = data["access_token"]
        with self.lock:
            self.derived.add(token)
            self.ts_token = (token, time.time() + int(data.get("expires_in", 3600)))
        return token

    def http(self, provider, site, path, query):
        base = PROVIDERS[provider]["base"]
        context = None
        if provider == "proxmox":
            url = site.get("url")
            if not url or not url.startswith("https://"):
                raise FaError("proxmox.url in the site file must be an https:// address", 500)
            base = url.rstrip("/") + "/api2/json"
            ca_file = site.get("ca_file")
            context = ssl.create_default_context(cafile=ca_file) if ca_file else None
        url = base + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        headers = {
            "Authorization": self.auth_header(provider),
            "Accept": "application/json",
            "User-Agent": "fleet-admin-fa/1",
        }
        if provider == "github":
            headers["Accept"] = "application/vnd.github+json"
            headers["X-GitHub-Api-Version"] = "2022-11-28"
        req = urllib.request.Request(url, method="GET", headers=headers)
        opener = NO_REDIRECTS if context is None else build_opener(context)
        try:
            with opener.open(req, timeout=HTTP_TIMEOUT) as resp:
                status, raw = resp.status, resp.read(MAX_RESPONSE_BYTES + 1)
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read(MAX_RESPONSE_BYTES + 1)
        except urllib.error.URLError as e:
            raise FaError(f"{provider} unreachable: {e.reason}", 502) from None
        if len(raw) > MAX_RESPONSE_BYTES:
            raise FaError(f"{provider} response too large; narrow it with page/per_page", 502)
        text = redact(raw.decode("utf-8", "replace"), self.secrets())
        try:
            data = json.loads(text)
        except json.JSONDecodeError:
            data = text
        if 300 <= status < 400:
            raise FaError(f"{provider} answered with a redirect ({status}); fa doesn't follow them", 502)
        if status >= 400:
            raise FaError(f"{provider} returned {status}: {json.dumps(data)[:500]}", 502)
        # Slack answers 200 with {"ok": false, "error": ...} on failure.
        if provider == "slack" and isinstance(data, dict) and data.get("ok") is False:
            raise FaError(f"slack returned an error: {str(data.get('error'))[:200]}", 502)
        return status, data


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        broker = self.server.broker
        caller = peer_name(self.request)
        self.request.settimeout(CLIENT_TIMEOUT)
        try:
            raw = self.rfile.readline(MAX_REQUEST_BYTES + 1)
        except (socket.timeout, OSError):
            broker.audit({"caller": caller, "op": None, "result": "refused", "status": 408,
                          "error": "client sent nothing in time"})
            return
        if len(raw) > MAX_REQUEST_BYTES:
            reply = {"ok": False, "status": 413, "error": "request too large"}
            broker.audit({"caller": caller, "op": None, "result": "refused", "status": 413,
                          "error": "request too large"})
        else:
            try:
                req = json.loads(raw.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                req = None
            reply = broker.handle(req, caller)
        out = redact(json.dumps(reply), broker.secrets())
        self.wfile.write(out.encode() + b"\n")


def peer_uid(sock):
    """The calling user's uid, from the kernel, not from anything it sent."""
    if hasattr(socket, "SO_PEERCRED"):  # Linux: struct ucred {pid, uid, gid}
        creds = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        return struct.unpack("3i", creds)[1]
    # macOS: LOCAL_PEERCRED at level SOL_LOCAL (0) gives struct xucred
    # {u_int cr_version; uid_t cr_uid; short cr_ngroups; gid_t cr_groups[16]}.
    raw = sock.getsockopt(getattr(socket, "SOL_LOCAL", 0), getattr(socket, "LOCAL_PEERCRED", 1),
                          struct.calcsize("IIh16I"))
    return struct.unpack_from("II", raw)[1]


def peer_name(sock):
    try:
        uid = peer_uid(sock)
    except (OSError, struct.error):
        return "unknown"
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return f"uid:{uid}"


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def serve(opts):
    broker = Broker(opts.policy, opts.site, opts.audit, os.environ.get("CREDENTIALS_DIRECTORY"))
    if os.environ.get("LISTEN_FDS") == "1" and os.environ.get("LISTEN_PID") == str(os.getpid()):
        server = Server(opts.socket, Handler, bind_and_activate=False)
        server.socket = socket.socket(fileno=3)
    else:
        # Without socket activation (macOS launchd): bind it ourselves. The
        # socket's directory decides who can reach it (on macOS a new file
        # takes its directory's group, here the client group).
        if os.path.exists(opts.socket):
            os.unlink(opts.socket)
        server = Server(opts.socket, Handler)
        os.chmod(opts.socket, 0o660)
    server.broker = broker
    print(f"fa: serving; credentials loaded: {', '.join(sorted(broker.creds)) or 'none'}",
          file=sys.stderr, flush=True)
    server.serve_forever()


# ── Client ───────────────────────────────────────────────────────────────────

def call(opts):
    params = {}
    for item in opts.param or []:
        key, sep, value = item.partition("=")
        if not sep:
            sys.exit(f"fa: --param needs key=value, got {item!r}")
        params[key] = value
    args = {}
    spec = OPS.get(opts.op, {})
    for name, value in zip(spec.get("args", []), opts.args):
        args[name] = value
    if len(opts.args) > len(spec.get("args", [])):
        sys.exit(f"fa: {opts.op} takes {len(spec.get('args', []))} argument(s)")
    req = json.dumps({"op": opts.op, "args": args, "params": params}).encode() + b"\n"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        try:
            s.connect(opts.socket)
        except OSError as e:
            sys.exit(f"fa: can't reach the broker at {opts.socket}: {e.strerror}")
        s.sendall(req)
        chunks = []
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
    raw = b"".join(chunks)
    if not raw:
        sys.exit("fa: the broker closed the connection without a reply (see its journal)")
    reply = json.loads(raw.decode())
    json.dump(reply, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0 if reply.get("ok") else 1


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv and argv[0] == "serve":
        srv = argparse.ArgumentParser(prog="fa serve", description="Run the broker daemon.")
        srv.add_argument("--socket", default=os.environ.get("FA_SOCKET", DEFAULT_SOCKET))
        srv.add_argument("--policy", default=os.environ.get("FA_POLICY", DEFAULT_POLICY))
        srv.add_argument("--site", default=os.environ.get("FA_SITE", DEFAULT_SITE))
        srv.add_argument("--audit", default=os.environ.get("FA_AUDIT", DEFAULT_AUDIT))
        serve(srv.parse_args(argv[1:]))
        return 0
    client = argparse.ArgumentParser(prog="fa", description="Run one broker op, e.g. `fa cloudflare.dns example.com`.")
    client.add_argument("--socket", default=os.environ.get("FA_SOCKET", DEFAULT_SOCKET))
    client.add_argument("--param", "-p", action="append", metavar="KEY=VALUE", help="query parameter, repeatable")
    client.add_argument("op", help="op name, e.g. fa.ops")
    client.add_argument("args", nargs="*", help="positional arguments the op takes")
    return call(client.parse_args(argv))


if __name__ == "__main__":
    sys.exit(main())
