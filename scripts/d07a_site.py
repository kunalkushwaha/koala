#!/usr/bin/env python3
"""D07a stand-in website on the Mac, reached from the VM through a
host-service grant. Test-only.

  d07a_site.py PORT_FILE CAPTURE TAG

  /        a page whose #title holds TAG
  /login   a form; posting user=NAME sets d07session (a random value, for a
           day: a persistent cookie) and redirects to /whoami
  /whoami  "signed in as NAME" with a valid d07session, else "signed out"
  /banner  a solid magenta page (#ff0080), to find on the VM's screen
Requests are appended to CAPTURE (method, path, whether the cookie was valid)."""
import http.server
import json
import os
import secrets
import sys
import threading
import time
import urllib.parse

PORT_FILE, CAPTURE, TAG = sys.argv[1:4]
lock = threading.Lock()
sessions = {}


def page(title, body):
    return (f"<!doctype html><html><head><meta charset=utf-8><title>{title}</title></head>"
            f"<body style='margin:0;font-family:sans-serif'>{body}</body></html>").encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def session(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            name, _, value = part.strip().partition("=")
            if name == "d07session":
                with lock:
                    return sessions.get(value)
        return None

    def send(self, status, data, headers=()):
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)
        signed_in = self.session() is not None  # before taking the lock: session() takes it too
        with lock, open(CAPTURE, "a") as f:
            f.write(json.dumps({"at": time.time(), "method": self.command, "path": self.path, "status": status,
                                "session": signed_in}) + "\n")

    def do_GET(self):
        if self.path == "/":
            return self.send(200, page("D07a", f"<h1 id=title>Koala D07a {TAG}</h1><a href=/login>sign in</a>"))
        if self.path == "/login":
            return self.send(200, page("Sign in", "<form method=post action=/login><input name=user>"
                                                  "<button type=submit>Sign in</button></form>"))
        if self.path == "/whoami":
            user = self.session()
            return self.send(200, page("Who", f"<p id=who>{'signed in as ' + user if user else 'signed out'}</p>"))
        if self.path == "/banner":
            return self.send(200, page("Banner", "<div style='width:100vw;height:100vh;background:#ff0080'></div>"))
        return self.send(404, page("404", "not found"))

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        user = urllib.parse.parse_qs(raw).get("user", [""])[0][:32]
        value = secrets.token_hex(16)
        with lock:
            sessions[value] = user
        return self.send(303, b"", [("Location", "/whoami"),
                                     ("Set-Cookie", f"d07session={value}; Max-Age=86400; Path=/; HttpOnly")])


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
