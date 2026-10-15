#!/usr/bin/env python3
"""D07b stand-in model: an OpenAI-compatible TLS upstream for the agent,
reached through the broker. Test-only.

  d07b_model.py CERT KEY PORT_FILE CAPTURE KEYFILE

POST /v1/chat/completions answers deterministically from the post in the
last message (JSON with id, author and text): reply for posts about
"koala", not otherwise; for post 1006, a 400-character reply (the agent must
refuse it). A compose request ({"task": "compose", ...}, D07c) gets a fixed
post about the topic. Each request is appended to CAPTURE with the post's
ID ("compose" for those), the model, and whether the Authorization header
carried the key in KEYFILE (never the key itself)."""
import http.server
import json
import os
import ssl
import sys
import threading
import time

CERT, KEY, PORT_FILE, CAPTURE, KEYFILE = sys.argv[1:6]
SECRET = open(KEYFILE).read().strip()
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = json.loads(raw or b"{}")
        try:
            post = json.loads(body["messages"][-1]["content"])
        except (ValueError, KeyError, IndexError, TypeError):
            post = {}
        text = str(post.get("text", "")).lower()
        if post.get("task") == "compose":
            post["id"] = "compose"
            answer = {"post": True, "text": f"A {post.get('topic')} thought: microVMs give each agent its own sandbox (compose)"}
        elif "koala" in text:
            reply = ("x" * 400) if post.get("id") == "1006" else \
                f"Thanks @{post.get('author')}, a good point about koala microVMs ({post.get('id')})"
            answer = {"reply": True, "text": reply}
        else:
            answer = {"reply": False, "text": ""}
        with lock, open(CAPTURE, "a") as f:
            f.write(json.dumps({"at": time.time(), "path": self.path, "model": body.get("model"), "post": post.get("id"),
                                "keyOk": self.headers.get("Authorization") == "Bearer " + SECRET,
                                "reply": answer.get("reply", answer.get("post"))}) + "\n")
        self.send_json(200, {"id": "chatcmpl-d07b", "object": "chat.completion", "created": int(time.time()),
                             "model": body.get("model"), "choices": [{"index": 0, "finish_reason": "stop",
                             "message": {"role": "assistant", "content": json.dumps(answer)}}]})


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
