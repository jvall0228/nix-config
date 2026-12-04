"""Unit tests for fa.py. Run: python3 -m unittest -v test_fa (from this dir).

They stand up a fake provider on 127.0.0.1 and a broker on a temp Unix socket,
so they need no network and no real tokens.
"""

import http.server
import io
import json
import os
import pwd
import re
import socket
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fa  # noqa: E402

TOKEN = "cf-secret-token-0123456789abcdef"


class FakeProvider(http.server.BaseHTTPRequestHandler):
    seen = []
    headers = []

    def do_GET(self):  # noqa: N802
        FakeProvider.seen.append((self.path, self.headers.get("Authorization")))
        FakeProvider.headers.append({k.lower(): v for k, v in self.headers.items()})
        if self.path.startswith("/redirect"):
            # Try to bounce the request (and its token) somewhere else.
            self.send_response(302)
            self.send_header("Location", "/echo")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path.endswith("/hooks"):
            body = [{"id": 1, "config": {"url": "https://hooks.example.com/services/T0/B0/s3cr3t",
                                         "content_type": "json"}}]
        elif self.path.startswith("/zones?"):
            body = {"result": [{"id": "zone123", "name": "example.net"}]}
        elif self.path.startswith("/team.info"):
            body = {"ok": False, "error": "invalid_auth"}
        elif self.path.startswith("/echo"):
            body = {"leak": self.headers.get("Authorization")}
        else:
            body = {"path": self.path}
        raw = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *args):
        pass


class FaTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeProvider)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        self.policy = os.path.join(d, "policy.json")
        self.site = os.path.join(d, "site.json")
        self.audit = os.path.join(d, "audit.jsonl")
        self.creds = os.path.join(d, "creds")
        os.mkdir(self.creds)
        with open(os.path.join(self.creds, "fa-cf-read"), "w") as f:
            f.write(TOKEN + "\n")
        self.write_policy({"cloudflare.zones": "auto", "cloudflare.dns": "auto",
                           "cloudflare.workers": "ask", "fa.audit": "auto", "fa.status": "auto"})
        with open(self.site, "w") as f:
            json.dump({"cloudflare": {"account_id": "acct42", "zones": ["example.net"]},
                       "github": {"owners": ["octo"]}}, f)
        self.saved = {name: dict(conf) for name, conf in fa.PROVIDERS.items()}
        for name in ("cloudflare", "slack", "github"):
            fa.PROVIDERS[name]["base"] = self.base
        FakeProvider.seen.clear()
        FakeProvider.headers.clear()

    def tearDown(self):
        for name, conf in self.saved.items():
            fa.PROVIDERS[name].update(conf)
        fa.OPS.pop("cloudflare.echo", None)
        self.tmp.cleanup()

    def add_cred(self, name, value):
        with open(os.path.join(self.creds, name), "w") as f:
            f.write(value)

    def write_policy(self, ops, default="never"):
        with open(self.policy, "w") as f:
            json.dump({"version": 1, "default": default, "ops": ops}, f)

    def broker(self):
        return fa.Broker(self.policy, self.site, self.audit, self.creds)

    def quiet(self, fn, *args):
        with redirect_stderr(io.StringIO()):
            return fn(*args)

    # ── policy and validation ──

    def test_policy_rejects_unknown_op_and_bad_tier(self):
        self.write_policy({"cloudflare.nuke": "auto"})
        with self.assertRaises(ValueError):
            fa.load_policy(self.policy)
        self.write_policy({"cloudflare.zones": "sometimes"})
        with self.assertRaises(ValueError):
            fa.load_policy(self.policy)

    def test_unlisted_op_falls_back_to_default(self):
        policy = fa.load_policy(self.policy)
        self.assertEqual(fa.tier_for(policy, "digitalocean.droplets"), "never")
        self.assertEqual(fa.tier_for(policy, "not.an.op"), "never")

    def test_validate_rejects_bad_input(self):
        bad = [
            {"op": "nope"},
            {"op": "cloudflare.zones", "params": {"evil": "1"}},
            {"op": "cloudflare.zones", "params": {"name": "a/../b"}},
            {"op": "cloudflare.zones", "params": {"name": "x?y=1"}},
            {"op": "cloudflare.zones", "params": {"name": "example.net\n"}},
            {"op": "github.hooks", "args": {"owner": "..", "repo": "x"}},
            {"op": "github.hooks", "args": {"owner": "octo", "repo": "."}},
            {"op": "cloudflare.dns"},
            {"op": "cloudflare.dns", "args": {"zone": "example.net", "extra": "1"}},
            ["not", "an", "object"],
        ]
        for req in bad:
            with self.subTest(req=req), self.assertRaises(fa.FaError):
                fa.validate_request(req)

    def test_cursor_params_take_base64_but_nothing_else_does(self):
        op, _, params = fa.validate_request(
            {"op": "slack.users", "params": {"cursor": "dXNlcjpVMEc5/V0ZYTlo=", "limit": "200"}})
        self.assertEqual(params["cursor"], "dXNlcjpVMEc5/V0ZYTlo=")
        for bad in ({"cursor": "a b"}, {"cursor": "x&y=1"}, {"limit": "1/2"}):
            with self.subTest(bad=bad), self.assertRaises(fa.FaError):
                fa.validate_request({"op": "slack.users", "params": bad})

    def test_ops_nix_lists_every_op(self):
        here = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(here, "ops.nix")) as f:
            listed = re.findall(r'^\s*"([a-z.-]+)"', f.read(), re.M)
        self.assertEqual(sorted(listed), sorted(fa.OPS))

    def test_fill_encodes_paths_but_not_query_twice(self):
        self.assertEqual(fa.fill("/a/{x}", {"x": "b:c"}), "/a/b%3Ac")
        self.assertEqual(fa.fill("{x}", {"x": "b:c"}, quote=False), "b:c")
        with self.assertRaises(fa.FaError):
            fa.fill("/a/{x}", {"x": "b/c"})

    def test_redact(self):
        self.assertEqual(fa.redact("x " + TOKEN + " y", {TOKEN}), "x [redacted] y")
        self.assertEqual(fa.redact("short", {"short"}), "short")  # too short to be a token

    # ── broker behaviour ──

    def test_auto_op_calls_provider_with_token_and_audits(self):
        reply = self.quiet(self.broker().handle, {"op": "cloudflare.zones", "params": {"per_page": "5"}}, "agent")
        self.assertTrue(reply["ok"], reply)
        path, auth = FakeProvider.seen[-1]
        self.assertEqual(auth, "Bearer " + TOKEN)
        self.assertIn("account.id=acct42", path)
        self.assertIn("per_page=5", path)
        with open(self.audit) as f:
            line = json.loads(f.readlines()[-1])
        self.assertEqual((line["op"], line["result"], line["caller"]), ("cloudflare.zones", "ok", "agent"))
        with open(self.audit) as f:
            self.assertNotIn(TOKEN, f.read())

    def test_dns_resolves_only_allowed_zones(self):
        b = self.broker()
        reply = self.quiet(b.handle, {"op": "cloudflare.dns", "args": {"zone": "example.net"}}, "agent")
        self.assertTrue(reply["ok"], reply)
        self.assertEqual(reply["data"]["path"], "/zones/zone123/dns_records")
        reply = self.quiet(b.handle, {"op": "cloudflare.dns", "args": {"zone": "other.com"}}, "agent")
        self.assertEqual(reply["status"], 403)

    def test_ask_and_never_tiers_refuse_without_calling_out(self):
        b = self.broker()
        ask = self.quiet(b.handle, {"op": "cloudflare.workers"}, "agent")
        never = self.quiet(b.handle, {"op": "digitalocean.droplets"}, "agent")
        self.assertEqual((ask["ok"], ask["status"]), (False, 403))
        self.assertEqual((never["ok"], never["status"]), (False, 403))
        self.assertEqual(FakeProvider.seen, [])

    def test_missing_credentials(self):
        self.write_policy({"tailscale.devices": "auto"})
        reply = self.quiet(self.broker().handle, {"op": "tailscale.devices"}, "agent")
        self.assertEqual(reply["status"], 503)
        self.assertIn("fa-ts-client-id", reply["error"])

    def test_token_echoed_by_provider_is_redacted(self):
        fa.OPS["cloudflare.echo"] = {"provider": "cloudflare", "path": "/echo"}
        self.write_policy({"cloudflare.echo": "auto"})
        reply = self.quiet(self.broker().handle, {"op": "cloudflare.echo"}, "agent")
        self.assertNotIn(TOKEN, json.dumps(reply))
        self.assertIn(fa.REDACTED, json.dumps(reply))

    def test_github_repo_ops_only_for_listed_owners(self):
        self.add_cred("fa-gh-read", "github_pat_0123456789abcdef")
        self.write_policy({"github.hooks": "auto"})
        b = self.broker()
        reply = self.quiet(b.handle, {"op": "github.hooks", "args": {"owner": "octo", "repo": "infra"}}, "agent")
        self.assertTrue(reply["ok"], reply)
        self.assertEqual(FakeProvider.seen[-1][0], "/repos/octo/infra/hooks")
        # Webhook URLs can carry a secret, so only scheme and host come back.
        self.assertEqual(reply["data"][0]["config"]["url"], f"https://hooks.example.com/{fa.REDACTED}")
        self.assertEqual(FakeProvider.headers[-1].get("x-github-api-version"), "2022-11-28")
        reply = self.quiet(b.handle, {"op": "github.hooks", "args": {"owner": "someone", "repo": "x"}}, "agent")
        self.assertEqual(reply["status"], 403)
        self.assertEqual(len(FakeProvider.seen), 1)

    def test_redirects_are_refused_and_keep_the_token_home(self):
        fa.OPS["cloudflare.echo"] = {"provider": "cloudflare", "path": "/redirect"}
        self.write_policy({"cloudflare.echo": "auto"})
        reply = self.quiet(self.broker().handle, {"op": "cloudflare.echo"}, "agent")
        self.assertEqual((reply["ok"], reply["status"]), (False, 502))
        self.assertEqual([p for p, _ in FakeProvider.seen], ["/redirect"])

    def test_site_allowlists_must_be_lists(self):
        # A string would make `in` a substring match ("exam" in "example.net").
        for section, key in (("cloudflare", "zones"), ("github", "owners")):
            with self.subTest(section=section):
                with open(self.site, "w") as f:
                    json.dump({section: {key: "example.net"}}, f)
                with self.assertRaises(ValueError):
                    self.broker()

    def test_slack_ok_false_is_an_error(self):
        self.add_cred("fa-slack-read", "xoxb-0123456789-abcdef")
        self.write_policy({"slack.team": "auto"})
        reply = self.quiet(self.broker().handle, {"op": "slack.team"}, "agent")
        self.assertEqual((reply["ok"], reply["status"]), (False, 502))
        self.assertIn("invalid_auth", reply["error"])

    def test_peer_name_is_the_calling_user(self):
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        with a, b:
            self.assertEqual(fa.peer_name(a), pwd.getpwuid(os.getuid()).pw_name)

    def test_status_names_credentials_but_not_values(self):
        reply = self.quiet(self.broker().handle, {"op": "fa.status"}, "agent")
        self.assertEqual(reply["data"]["credentials"], ["fa-cf-read"])
        self.assertNotIn(TOKEN, json.dumps(reply))

    # ── socket round trip ──

    def test_socket_round_trip(self):
        sock_path = os.path.join(self.tmp.name, "fa.sock")
        server = fa.Server(sock_path, fa.Handler)
        server.broker = self.broker()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(io.StringIO()):
                code = fa.main(["--socket", sock_path, "fa.audit", "--param", "lines=5"])
            self.assertEqual(code, 0, out.getvalue())
            self.assertTrue(json.loads(out.getvalue())["ok"])
            with socket.socket(socket.AF_UNIX) as s, redirect_stderr(io.StringIO()):
                s.connect(sock_path)
                s.sendall(b"not json\n")
                reply = json.loads(s.makefile().readline())
            self.assertFalse(reply["ok"])
            with socket.socket(socket.AF_UNIX) as s, redirect_stderr(io.StringIO()):
                s.connect(sock_path)
                s.sendall(b"x" * (fa.MAX_REQUEST_BYTES + 10) + b"\n")
                reply = json.loads(s.makefile().readline())
            self.assertEqual(reply["status"], 413)
            with open(self.audit) as f:
                self.assertEqual(json.loads(f.readlines()[-1])["status"], 413)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
