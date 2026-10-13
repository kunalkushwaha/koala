#!/usr/bin/env python3
"""B01A3 stand-in model: an OpenAI-compatible TLS upstream for Hermes. Test-only.

  b01a3_model.py CERT KEY PORT_FILE CAPTURE MODEL

Serves HTTPS on 127.0.0.1 (an ephemeral port, written to PORT_FILE):
GET /v1/models lists MODEL, and POST /v1/chat/completions answers, streaming
or not. A user message "KOALA_TOOL TOKEN" gets one `terminal` tool call that
writes TOKEN and the uid to /tmp/koala-tool.txt in the guest; the tool's
result comes back as the final answer. Every request is appended to CAPTURE
with its method, path and all headers: this file is the upstream leg and the
only artifact allowed to hold the broker's credential."""
import hashlib
import http.server
import json
import os
import re
import ssl
import sys
import threading
import time

CERT, KEY, PORT_FILE, CAPTURE, MODEL = sys.argv[1:6]
lock = threading.Lock()


def record(entry):
    with lock, open(CAPTURE, "a") as f:
        f.write(json.dumps(entry) + "\n")


def text_of(content):
    if isinstance(content, list):
        return " ".join(str(part.get("text", "")) for part in content if isinstance(part, dict))
    return str(content or "")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Request-Id", "req-b01a3")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        record({"method": "GET", "path": self.path, "headers": dict(self.headers), "at": time.time()})
        if self.path == "/v1/models":
            return self.send_json(200, {"object": "list", "data": [
                {"id": MODEL, "object": "model", "owned_by": "koala-b01a3", "context_length": 131072}]})
        self.send_json(404, {"error": {"message": "not found", "type": "invalid_request_error"}})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        try:
            body = json.loads(raw)
        except ValueError:
            body = {}
        messages = body.get("messages") or []
        tools = [t.get("function", {}).get("name") for t in body.get("tools") or [] if isinstance(t, dict)]
        last = messages[-1] if messages else {}
        reply, call = self.answer(last, tools)
        record({"method": "POST", "path": self.path, "headers": dict(self.headers), "at": time.time(),
                "bytes": len(raw), "sha256": hashlib.sha256(raw).hexdigest(), "model": body.get("model"),
                "stream": bool(body.get("stream")), "roles": [m.get("role") for m in messages],
                "tools": len(tools), "last": text_of(last.get("content"))[:200],
                "reply": "tool_call" if call else reply[:200]})
        if self.path != "/v1/chat/completions":
            return self.send_json(404, {"error": {"message": "not found", "type": "invalid_request_error"}})
        if body.get("stream"):
            return self.stream(reply, call)
        message = {"role": "assistant", "content": reply}
        if call:
            message["tool_calls"] = [{k: v for k, v in call.items() if k != "index"}]
        self.send_json(200, {"id": "chatcmpl-b01a3", "object": "chat.completion", "created": int(time.time()),
                             "model": MODEL, "choices": [{"index": 0, "message": message,
                             "finish_reason": "tool_calls" if call else "stop"}],
                             "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}})

    @staticmethod
    def answer(last, tools):
        content = text_of(last.get("content"))
        if last.get("role") == "tool":
            return "Tool result: " + content[:300], None
        match = re.search(r"KOALA_TOOL ([a-z0-9-]{4,64})", content)
        if match and "terminal" in tools:
            command = f"echo koala-tool-ran {match.group(1)} uid=$(id -u) > /tmp/koala-tool.txt; cat /tmp/koala-tool.txt"
            return None, {"index": 0, "id": "call_b01a3", "type": "function",
                          "function": {"name": "terminal", "arguments": json.dumps({"command": command})}}
        return "Stand-in model reply to: " + content[:160], None

    def stream(self, reply, call):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        created = int(time.time())

        def event(delta, finish=None):
            chunk = {"id": "chatcmpl-b01a3", "object": "chat.completion.chunk", "created": created, "model": MODEL,
                     "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            if finish:
                chunk["usage"] = {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
            self.wfile.flush()
        event({"role": "assistant", "content": ""})
        if call:
            event({"tool_calls": [call]})
            event({}, "tool_calls")
        else:
            for word in reply.split(" "):
                event({"content": word + " "})
            event({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()
        self.close_connection = True


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(CERT, KEY)
server.socket = context.wrap_socket(server.socket, server_side=True)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.replace(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
