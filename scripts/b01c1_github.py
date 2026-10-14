#!/usr/bin/env python3
"""B01C1 stand-in GitHub API, on TLS. Test-only.

  b01c1_github.py CERT KEY PORT_FILE CAPTURE PUBLIC_KEY APP_ID INSTALLATION PRIVDIR TAG

Like GitHub for a GitHub App:
- POST /app/installations/INSTALLATION/access_tokens needs a JWT signed with
  the App's key (RS256, verified with `openssl` and PUBLIC_KEY), iss APP_ID,
  issued at most 60 s ahead and living at most 600 s. It mints a `ghs_` token
  for 120 s, limited to the requested repositories and permissions.
- REST calls need `Authorization: Bearer TOKEN`: issued, unexpired, not
  revoked, and allowed for the repository and permission:
  GET /repos/O/R, GET /repos/O/R/contents/PATH... (reflect.txt answers with
  the Authorization header), GET /repos/O/R/issues, and
  POST /repos/O/R/issues/N/comments (issues: write).
- POST /__control/revoke, from the Mac only (never brokered), revokes every token.
Every request is appended to CAPTURE with tokens named, never written: token-1,
token-2... Issued tokens are appended to PRIVDIR/issued for the canary scan."""
import base64
import http.server
import json
import os
import secrets
import ssl
import subprocess
import sys
import tempfile
import threading
import time

CERT, KEY, PORT_FILE, CAPTURE, PUBLIC_KEY, APP_ID, INSTALLATION, PRIVDIR, TAG = sys.argv[1:10]
TTL = 120
lock = threading.Lock()
tokens = {}  # token -> {"n", "expires", "repositories", "permissions", "revoked"}
LEVEL = {"read": 1, "write": 2, "admin": 3}


def record(entry):
    with lock, open(CAPTURE, "a") as f:
        f.write(json.dumps(entry) + "\n")


def b64url(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def verify_jwt(jwt):
    """The claims, or a reason it is refused."""
    parts = jwt.split(".")
    if len(parts) != 3:
        return None, "shape"
    try:
        header, claims, signature = json.loads(b64url(parts[0])), json.loads(b64url(parts[1])), b64url(parts[2])
    except ValueError:
        return None, "encoding"
    if header != {"alg": "RS256", "typ": "JWT"}:
        return None, "header"
    with tempfile.TemporaryDirectory(dir=PRIVDIR) as d:
        open(os.path.join(d, "in"), "wb").write((parts[0] + "." + parts[1]).encode())
        open(os.path.join(d, "sig"), "wb").write(signature)
        ok = subprocess.run(["openssl", "dgst", "-sha256", "-verify", PUBLIC_KEY, "-signature", os.path.join(d, "sig"),
                             os.path.join(d, "in")], capture_output=True).returncode == 0
    if not ok:
        return None, "signature"
    now = time.time()
    if str(claims.get("iss")) != APP_ID or not isinstance(claims.get("iat"), int) or not isinstance(claims.get("exp"), int):
        return None, "claims"
    if claims["iat"] > now + 60 or claims["exp"] - claims["iat"] > 600 or claims["exp"] <= now:
        return None, "times"
    return claims, None


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, obj, entry):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-GitHub-Request-Id", "B01C1:" + TAG)
        self.send_header("X-RateLimit-Remaining", "4999")
        self.end_headers()
        self.wfile.write(data)
        entry["status"] = status
        record(entry)

    def handle_any(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path, _, query = self.path.partition("?")
        auth = self.headers.get("Authorization") or ""
        entry = {"at": time.time(), "method": self.command, "path": path, "query": query,
                 "userAgent": self.headers.get("User-Agent"), "apiVersion": self.headers.get("X-GitHub-Api-Version"),
                 "accept": self.headers.get("Accept"), "bytes": len(raw)}
        if path == "/__control/revoke" and self.command == "POST":
            with lock:
                for t in tokens.values():
                    t["revoked"] = True
            entry["kind"] = "control"
            return self.reply(200, {"revoked": True}, entry)
        if path == f"/app/installations/{INSTALLATION}/access_tokens" and self.command == "POST":
            entry["kind"] = "mint"
            claims, reason = verify_jwt(auth[7:]) if auth.startswith("Bearer ") else (None, "no-jwt")
            entry["jwt"] = "verified" if claims else reason
            if claims:
                entry["jwtClaims"] = {"iss": claims["iss"], "lifetime": claims["exp"] - claims["iat"],
                                      "iatSkew": round(claims["iat"] - time.time())}
            if not claims:
                return self.reply(401, {"message": "A JSON web token could not be decoded"}, entry)
            try:
                scope = json.loads(raw or b"{}")
            except ValueError:
                scope = {}
            entry["scope"] = scope
            token = "ghs_" + secrets.token_urlsafe(27).replace("-", "a").replace("_", "b")[:36]
            with lock:
                n = len(tokens) + 1
                tokens[token] = {"n": n, "expires": time.time() + TTL, "repositories": scope.get("repositories"),
                                 "permissions": scope.get("permissions") or {}, "revoked": False}
                with open(os.path.join(PRIVDIR, "issued"), "a") as f:
                    f.write(token + "\n")
            entry["token"] = f"token-{n}"
            expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + TTL))
            return self.reply(201, {"token": token, "expires_at": expires, "permissions": scope.get("permissions") or {},
                                    "repository_selection": "selected" if scope.get("repositories") else "all"}, entry)
        # The REST API, with an installation token.
        entry["kind"] = "rest"
        with lock:
            t = tokens.get(auth[7:]) if auth.startswith("Bearer ") else None
        entry["token"] = f"token-{t['n']}" if t else ("missing" if not auth else "unknown")
        if not t or t["revoked"] or t["expires"] < time.time():
            if t:
                entry["token"] += "-revoked" if t["revoked"] else "-expired"
            return self.reply(401, {"message": "Bad credentials"}, entry)
        parts = path.split("/")
        if len(parts) < 4 or parts[1] != "repos":
            return self.reply(404, {"message": "Not Found"}, entry)
        owner, repo = parts[2], parts[3]
        if t["repositories"] is not None and repo not in t["repositories"]:
            entry["outOfScope"] = True
            return self.reply(404, {"message": "Not Found"}, entry)

        def needs(permission, level):
            return LEVEL.get(t["permissions"].get(permission, ""), 0) >= LEVEL[level] or not t["permissions"]

        rest = parts[4:]
        if self.command == "GET" and rest == []:
            return self.reply(200, {"id": 1, "name": repo, "full_name": f"{owner}/{repo}", "private": True}, entry)
        if self.command == "GET" and rest[:1] == ["contents"] and len(rest) > 1 and needs("contents", "read"):
            file = "/".join(rest[1:])
            entry["file"] = file
            content = auth.encode() if file == "reflect.txt" else f"koala file {TAG}: {file}\n".encode()
            entry["reflected"] = file == "reflect.txt"
            return self.reply(200, {"type": "file", "path": file, "encoding": "base64",
                                    "content": base64.b64encode(content).decode()}, entry)
        if self.command == "GET" and rest == ["issues"] and needs("issues", "read"):
            return self.reply(200, [{"number": 7, "title": f"issue {TAG}", "state": "open"}], entry)
        if self.command == "POST" and len(rest) == 3 and rest[0] == "issues" and rest[2] == "comments":
            if not needs("issues", "write"):
                entry["forbidden"] = "issues:write"
                return self.reply(403, {"message": "Resource not accessible by integration"}, entry)
            try:
                body = json.loads(raw).get("body", "")
            except ValueError:
                body = ""
            entry["comment"] = body
            return self.reply(201, {"id": 99, "body": body}, entry)
        return self.reply(404, {"message": "Not Found"}, entry)

    do_GET = do_POST = do_PATCH = do_DELETE = do_PUT = handle_any


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


server = Server(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(CERT, KEY)
server.socket = context.wrap_socket(server.socket, server_side=True)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
