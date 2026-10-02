#!/usr/bin/env python3
"""Two-origin TLS OCI registry used only by C03 integration tests."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import ssl
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def descriptor(media_type, body, platform=None):
    value = {
        "mediaType": media_type,
        "digest": "sha256:" + hashlib.sha256(body).hexdigest(),
        "size": len(body),
    }
    if platform: value["platform"] = platform
    return value


CONFIG = encoded({"architecture": "arm64", "os": "linux", "config": {}})
LAYER = b"koala-c03-layer\n" * 4096
CONFIG_DESC = descriptor("application/vnd.oci.image.config.v1+json", CONFIG)
LAYER_DESC = descriptor("application/vnd.oci.image.layer.v1.tar+gzip", LAYER)
MANIFEST = json.dumps({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "config": CONFIG_DESC,
    "layers": [LAYER_DESC],
}, sort_keys=True, indent=1).encode()
MANIFEST_DESC = descriptor(
    "application/vnd.oci.image.manifest.v1+json", MANIFEST,
    {"os": "linux", "architecture": "arm64", "variant": "v8"})
AMD_DESC = {
    "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "digest": "sha256:" + "d" * 64,
    "size": 123,
    "platform": {"os": "linux", "architecture": "amd64"},
}
INDEX = encoded({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.index.v1+json",
    "manifests": [AMD_DESC, MANIFEST_DESC],
})
UNSUPPORTED = encoded({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.index.v1+json",
    "manifests": [AMD_DESC],
})
MALFORMED_DESC = dict(MANIFEST_DESC); MALFORMED_DESC["size"] = -1
MALFORMED = encoded({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.index.v1+json",
    "manifests": [MALFORMED_DESC],
})
MISMATCH_DESC = dict(MANIFEST_DESC); MISMATCH_DESC["digest"] = "sha256:" + "e" * 64
MISMATCH = encoded({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.index.v1+json",
    "manifests": [MISMATCH_DESC],
})
TRUNCATED_LAYER_DESC = dict(LAYER_DESC); TRUNCATED_LAYER_DESC["size"] = len(LAYER) + 100
TRUNCATED_MANIFEST = encoded({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "config": CONFIG_DESC,
    "layers": [TRUNCATED_LAYER_DESC],
})
TRUNCATED_MANIFEST_DESC = descriptor(
    "application/vnd.oci.image.manifest.v1+json", TRUNCATED_MANIFEST,
    {"os": "linux", "architecture": "arm64"})
TRUNCATED_INDEX = encoded({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.index.v1+json",
    "manifests": [TRUNCATED_MANIFEST_DESC],
})


class State:
    def __init__(self, audit: Path):
        self.audit = audit
        self.lock = threading.Lock()
        self.registry_port = 0
        self.content_port = 0

    def log(self, origin, method, path, status, authorization):
        record = {
            "origin": origin, "method": method, "path": path, "status": status,
            "authorizationPresent": bool(authorization),
        }
        with self.lock:
            with self.audit.open("a", encoding="utf-8") as output:
                output.write(json.dumps(record, sort_keys=True) + "\n")


class Handler(BaseHTTPRequestHandler):
    server_version = "KoalaOCI/1"
    protocol_version = "HTTP/1.1"

    def log_message(self, *_): pass

    @property
    def state(self): return self.server.state

    def do_HEAD(self): self.handle_request(head=True)
    def do_GET(self): self.handle_request(head=False)

    def send(self, status, body=b"", media="application/octet-stream", headers=None, head=False):
        self.send_response(status)
        self.send_header("Content-Type", media)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items(): self.send_header(key, value)
        self.end_headers()
        if not head and body: self.wfile.write(body)
        self.state.log("registry", self.command, urlparse(self.path).path, status,
                       self.headers.get("Authorization"))

    def handle_request(self, head):
        parsed = urlparse(self.path); path = parsed.path
        if path == "/token":
            expected = "Basic " + base64.b64encode(b"developer:c03-super-secret").decode()
            query = parse_qs(parsed.query)
            if (self.headers.get("Authorization") != expected
                    or query.get("scope") != ["repository:private/demo:pull"]):
                self.send(403, head=head); return
            self.send(200, encoded({"token": "fixture-token"}), "application/json", head=head)
            return

        parts = path.strip("/").split("/")
        if len(parts) < 5 or parts[0] != "v2": self.send(404, head=head); return
        repo = "/".join(parts[1:3]); category = parts[3]; selector = "/".join(parts[4:])
        if repo == "private/demo" and self.headers.get("Authorization") != "Bearer fixture-token":
            realm = f"https://127.0.0.1:{self.state.registry_port}/token"
            challenge = f'Bearer realm="{realm}",service="koala-test",scope="repository:private/demo:pull"'
            self.send(401, headers={"WWW-Authenticate": challenge}, head=head); return

        if category == "manifests":
            if selector in ("latest", "v1"):
                choices = {
                    "unsupported/demo": UNSUPPORTED,
                    "malformed/demo": MALFORMED,
                    "mismatch/demo": MISMATCH,
                    "truncated/demo": TRUNCATED_INDEX,
                }
                body = choices.get(repo, INDEX)
            elif selector == MANIFEST_DESC["digest"]: body = MANIFEST
            elif selector == MISMATCH_DESC["digest"]: body = MANIFEST
            elif selector == TRUNCATED_MANIFEST_DESC["digest"]: body = TRUNCATED_MANIFEST
            else: self.send(404, head=head); return
            media = json.loads(body)["mediaType"]
            self.send(200, body, media, {"Docker-Content-Digest": "sha256:" + hashlib.sha256(body).hexdigest()}, head)
            return

        if category == "blobs":
            if selector == CONFIG_DESC["digest"]:
                self.send(200, CONFIG, "application/octet-stream", head=head); return
            if selector == LAYER_DESC["digest"]:
                location = f"https://127.0.0.1:{self.state.content_port}/content/{selector}"
                self.send(307, headers={"Location": location}, head=head); return
        self.send(404, head=head)


class ContentHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def do_HEAD(self): self.handle_request(True)
    def do_GET(self): self.handle_request(False)
    def handle_request(self, head):
        path = urlparse(self.path).path
        status = 200 if path == "/content/" + LAYER_DESC["digest"] else 404
        body = LAYER if status == 200 else b""
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers()
        if not head and body: self.wfile.write(body)
        self.server.state.log("content", self.command, path, status,
                              self.headers.get("Authorization"))


def server(handler, state, cert, key):
    instance = ThreadingHTTPServer(("127.0.0.1", 0), handler); instance.state = state
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(cert, key)
    instance.socket = context.wrap_socket(instance.socket, server_side=True)
    return instance


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cert", required=True); parser.add_argument("--key", required=True)
    parser.add_argument("--ready", required=True); parser.add_argument("--audit", required=True)
    args = parser.parse_args()
    state = State(Path(args.audit)); state.audit.write_text("")
    registry = server(Handler, state, args.cert, args.key)
    content = server(ContentHandler, state, args.cert, args.key)
    state.registry_port = registry.server_port; state.content_port = content.server_port
    for instance in (registry, content):
        threading.Thread(target=instance.serve_forever, daemon=True).start()
    metadata = {
        "registry": f"127.0.0.1:{state.registry_port}",
        "content": f"127.0.0.1:{state.content_port}",
        "manifestDigest": MANIFEST_DESC["digest"],
        "configDigest": CONFIG_DESC["digest"], "layerDigest": LAYER_DESC["digest"],
    }
    Path(args.ready).write_text(json.dumps(metadata, sort_keys=True) + "\n")
    threading.Event().wait()


if __name__ == "__main__": main()
