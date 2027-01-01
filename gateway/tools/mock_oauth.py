#!/usr/bin/env python3
"""Mock OAuth provider for the Standby milestone-3 smoke test.

One HTTP server plays both providers, GitHub- and Google-shaped, under
/{provider}/authorize|token|userinfo. It is a faithful double, not a
rubber stamp:

- authorize records the PKCE code_challenge from the gateway's URL and
  302s back to the gateway's redirect_uri with a fresh code;
- token verifies the PKCE verifier against the recorded challenge,
  requires the shared mock client secret, and treats every code as
  SINGLE-USE — a replayed code gets invalid_grant, like the real
  providers;
- userinfo answers in each provider's own shape (GitHub: numeric id;
  Google: sub claim) for the persona bound to the access token.

Personas are set through POST /control/persona so the smoke can act
out distinct people: {"provider", "subject", "email", "email_verified",
"name"}. The persona in force when authorize runs is bound to the code
(and then to the token), like a real login session.

Usage: mock_oauth.py [port]   (default 8796)
"""
import base64
import hashlib
import json
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8796
MOCK_SECRET = "mock-secret"

DEFAULT_PERSONAS = {
    "github": {"subject": "1001", "email": "default@example.com",
               "email_verified": True, "name": "Mock User"},
    "google": {"subject": "g-1001", "email": "default@example.com",
               "email_verified": True, "name": "Mock User"},
}
personas = dict(DEFAULT_PERSONAS)
codes = {}   # code -> {provider, challenge, persona, used}
tokens = {}  # access_token -> {provider, persona}
counter = [0]


def log(msg):
    print(f"mock-oauth: {msg}", flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep the evidence log clean
        pass

    def _send(self, status, body=b"", ctype="application/json", extra=None):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)
        self.close_connection = True

    def _json(self, status, obj, extra=None):
        self._send(status, json.dumps(obj).encode(), extra=extra)

    # ---------- control ----------
    def do_POST(self):
        parts = urllib.parse.urlsplit(self.path)
        path = parts.path.strip("/").split("/")
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        if path == ["control", "persona"]:
            data = json.loads(raw or b"{}")
            provider = data.get("provider", "")
            if provider not in DEFAULT_PERSONAS:
                return self._json(400, {"error": "unknown provider"})
            personas[provider] = {
                "subject": str(data.get("subject", "")),
                "email": data.get("email", ""),
                "email_verified": bool(data.get("email_verified", False)),
                "name": data.get("name", ""),
            }
            log(f"persona set for {provider}: {personas[provider]}")
            return self._json(200, {"ok": True})
        if len(path) == 2 and path[1] == "token":
            return self._token(path[0], raw)
        return self._json(404, {"error": "not found"})

    # ---------- authorize ----------
    def do_GET(self):
        parts = urllib.parse.urlsplit(self.path)
        path = parts.path.strip("/").split("/")
        if path == ["health"]:
            return self._json(200, {"ok": True})
        if len(path) == 2 and path[1] == "authorize":
            return self._authorize(path[0], urllib.parse.parse_qs(parts.query))
        if len(path) == 2 and path[1] == "userinfo":
            return self._userinfo(path[0])
        return self._json(404, {"error": "not found"})

    def _authorize(self, provider, q):
        if provider not in DEFAULT_PERSONAS:
            return self._json(404, {"error": "unknown provider"})
        redirect_uri = (q.get("redirect_uri") or [""])[0]
        state = (q.get("state") or [""])[0]
        challenge = (q.get("code_challenge") or [""])[0]
        method = (q.get("code_challenge_method") or [""])[0]
        if not redirect_uri or not state or not challenge or method != "S256":
            return self._json(400, {"error": "authorize requires redirect_uri, state, S256 code_challenge"})
        counter[0] += 1
        code = f"mock-{provider}-{counter[0]}"
        codes[code] = {"provider": provider, "challenge": challenge,
                       "persona": dict(personas[provider]), "used": False}
        loc = redirect_uri + "?" + urllib.parse.urlencode({"code": code, "state": state})
        log(f"{provider} authorize -> code {code} (persona {personas[provider]['subject']})")
        return self._send(302, b"", extra={"Location": loc})

    # ---------- token ----------
    def _token(self, provider, raw):
        form = urllib.parse.parse_qs(raw.decode())
        get = lambda k: (form.get(k) or [""])[0]
        code = get("code")
        rec = codes.get(code)
        if rec is None or rec["provider"] != provider or rec["used"]:
            log(f"{provider} token: code {code!r} rejected (unknown or replayed)")
            return self._json(400, {"error": "invalid_grant"})
        if get("client_secret") != MOCK_SECRET:
            return self._json(401, {"error": "invalid_client"})
        verifier = get("code_verifier")
        digest = hashlib.sha256(verifier.encode()).digest()
        challenge = base64.urlsafe_b64encode(digest).rstrip(b"=").decode()
        if challenge != rec["challenge"]:
            log(f"{provider} token: PKCE verifier mismatch for code {code}")
            return self._json(400, {"error": "invalid_grant", "error_description": "PKCE mismatch"})
        rec["used"] = True
        counter[0] += 1
        token = f"mock-at-{provider}-{counter[0]}"
        tokens[token] = {"provider": provider, "persona": rec["persona"]}
        log(f"{provider} token: code {code} exchanged -> {token}")
        return self._json(200, {"access_token": token, "token_type": "Bearer", "expires_in": 3600})

    # ---------- userinfo ----------
    def _userinfo(self, provider):
        auth = self.headers.get("Authorization") or ""
        token = auth[7:] if auth.startswith("Bearer ") else ""
        rec = tokens.get(token)
        if rec is None or rec["provider"] != provider:
            return self._json(401, {"error": "invalid_token"})
        p = rec["persona"]
        if provider == "github":
            subject = p["subject"]
            body = {"id": int(subject) if subject.isdigit() else subject,
                    "login": p["name"].lower().replace(" ", "-") or "mock-user",
                    "name": p["name"], "email": p["email"],
                    "email_verified": p["email_verified"]}
        else:
            body = {"sub": p["subject"], "email": p["email"],
                    "email_verified": p["email_verified"], "name": p["name"]}
        log(f"{provider} userinfo -> {body}")
        return self._json(200, body)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    log(f"listening on 127.0.0.1:{PORT}")
    server.serve_forever()
