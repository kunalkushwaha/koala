#!/usr/bin/env python3
"""D13: the model for the real-VM run, as the broker sees a provider.

TLS on 127.0.0.1 (the policy pins this leaf), forwarding /v1/... to Ollama's
OpenAI-compatible API on the Mac, streaming the answer back as it comes.
Each request is recorded as one JSON line: the path, the model asked for, the
number of tools offered, the body's size, the status and the time. Bodies
and headers are not recorded.

  model_proxy.py CERT KEY PORT_FILE CAPTURE [OLLAMA=http://127.0.0.1:11434]

D13_PORT binds a fixed port (the policy's origin names it). D13_SERVE_MODEL
sends every request to that Ollama model instead of the one asked for; the
capture records both, so the substitution is visible.
"""
import http.client
import http.server
import json
import os
import socketserver
import ssl
import sys
import threading
import time
import urllib.parse

CERT, KEY, PORT_FILE, CAPTURE = sys.argv[1:5]
OLLAMA = urllib.parse.urlsplit(sys.argv[5] if len(sys.argv) > 5 else "http://127.0.0.1:11434")
lock = threading.Lock()


def record(entry):
    with lock, open(CAPTURE, "a") as f:
        f.write(json.dumps(entry) + "\n")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def forward(self):
        started = time.time()
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        entry = {"method": self.command, "path": self.path, "bytes": len(body)}
        if body:
            try:
                doc = json.loads(body)
                asked = doc.get("model")
                if os.environ.get("D13_SERVE_MODEL") and "model" in doc:
                    entry["served"] = doc["model"] = os.environ["D13_SERVE_MODEL"]
                    body = json.dumps(doc).encode()
                entry.update(model=asked, tools=len(doc.get("tools") or []),
                             stream=bool(doc.get("stream")), messages=len(doc.get("messages") or []))
            except ValueError:
                entry["json"] = False
        upstream = http.client.HTTPConnection(OLLAMA.hostname, OLLAMA.port or 80, timeout=900)
        try:
            upstream.request(self.command, self.path, body=body or None,
                             headers={"Content-Type": self.headers.get("Content-Type", "application/json")})
            response = upstream.getresponse()
            self.send_response(response.status)
            self.send_header("Content-Type", response.getheader("Content-Type", "application/json"))
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            sent = 0
            while chunk := response.read1(65536):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
                sent += len(chunk)
            self.wfile.write(b"0\r\n\r\n")
            entry.update(status=response.status, responseBytes=sent)
        except Exception as error:  # recorded, and the client sees a 502
            entry["error"] = type(error).__name__
            try:
                self.send_response(502)
                self.send_header("Content-Length", "0")
                self.end_headers()
            except Exception:
                pass
        finally:
            upstream.close()
            entry["seconds"] = round(time.time() - started, 2)
            entry["at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            record(entry)

    do_GET = do_POST = forward


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


server = Server(("127.0.0.1", int(os.environ.get("D13_PORT", "0"))), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(CERT, KEY)
server.socket = context.wrap_socket(server.socket, server_side=True)
with open(PORT_FILE, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
