#!/usr/bin/env python3
"""Two-origin TLS OCI registry used only by C03 integration tests."""

from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import io
import json
import ssl
import tarfile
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


def tar(entries):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for entry in entries:
            info = tarfile.TarInfo(entry["name"])
            info.mtime = 1_700_000_000
            info.mode = entry.get("mode", 0o644)
            info.uid = entry.get("uid", 0)
            info.gid = entry.get("gid", 0)
            kind = entry.get("kind", "file")
            if kind == "dir":
                info.type = tarfile.DIRTYPE; info.size = 0
                archive.addfile(info)
            elif kind == "symlink":
                info.type = tarfile.SYMTYPE; info.linkname = entry["target"]; info.size = 0
                archive.addfile(info)
            elif kind == "hardlink":
                info.type = tarfile.LNKTYPE; info.linkname = entry["target"]; info.size = 0
                archive.addfile(info)
            elif kind == "char":
                info.type = tarfile.CHRTYPE; info.devmajor = 1; info.devminor = 3; info.size = 0
                archive.addfile(info)
            else:
                body = entry.get("body", b"")
                info.size = len(body)
                if "xattr" in entry:
                    info.pax_headers = {"SCHILY.xattr.user.koala": entry["xattr"]}
                archive.addfile(info, io.BytesIO(body))
    return output.getvalue()


def prepared_image(layer_tars, bad_diffid=False, trailing_gzip=False, layer_media=None):
    compressed = [gzip.compress(layer, compresslevel=6, mtime=0) for layer in layer_tars]
    if trailing_gzip: compressed[-1] += b"koala-trailing-data"
    media = layer_media or "application/vnd.oci.image.layer.v1.tar+gzip"
    layer_descs = [descriptor(media, body)
                   for body in compressed]
    diffids = ["sha256:" + hashlib.sha256(layer).hexdigest() for layer in layer_tars]
    if bad_diffid: diffids[-1] = "sha256:" + "0" * 64
    config = encoded({
        "architecture": "arm64", "os": "linux", "config": {},
        "rootfs": {"type": "layers", "diff_ids": diffids},
    })
    config_desc = descriptor("application/vnd.oci.image.config.v1+json", config)
    manifest = json.dumps({
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "config": config_desc,
        "layers": layer_descs,
    }, sort_keys=True, indent=1).encode()
    manifest_desc = descriptor(
        "application/vnd.oci.image.manifest.v1+json", manifest,
        {"os": "linux", "architecture": "arm64", "variant": "v8"})
    index = encoded({
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": [manifest_desc],
    })
    blobs = {config_desc["digest"]: config}
    blobs.update({item["digest"]: body for item, body in zip(layer_descs, compressed)})
    return {"index": index, "manifest": manifest, "manifest_desc": manifest_desc,
            "config_desc": config_desc, "layer_descs": layer_descs, "blobs": blobs,
            "diffids": diffids}


BASE_LAYER = tar([
    {"name": "etc", "kind": "dir", "mode": 0o755},
    {"name": "etc/passwd", "body": b"root:x:0:0:root:/root:/bin/sh\nagent:x:1001:1001:Agent:/home/agent:/bin/sh\n"},
    {"name": "app", "kind": "dir", "mode": 0o755},
    {"name": "app/remove.txt", "body": b"remove-me\n"},
    {"name": "app/keep.txt", "body": b"old\n"},
    {"name": "app/opaque", "kind": "dir", "mode": 0o755},
    {"name": "app/opaque/old.txt", "body": b"old-opaque\n"},
    {"name": "home", "kind": "dir", "mode": 0o755},
    {"name": "home/agent", "kind": "dir", "mode": 0o750, "uid": 1001, "gid": 1001},
])
UPDATE_LAYER = tar([
    {"name": "app/.wh.remove.txt", "body": b""},
    {"name": "app/keep.txt", "body": b"new\n", "mode": 0o640,
     "uid": 1001, "gid": 1001, "xattr": "present"},
    {"name": "app/opaque/.wh..wh..opq", "body": b""},
    {"name": "app/opaque/new.txt", "body": b"new-opaque\n"},
    {"name": "app/keep-hard", "kind": "hardlink", "target": "app/keep.txt"},
    {"name": "app/relative-link", "kind": "symlink", "target": "keep.txt"},
    {"name": "app/absolute-link", "kind": "symlink", "target": "/etc/passwd"},
    {"name": "home/agent/data", "body": b"agent-data\n", "mode": 0o640,
     "uid": 1001, "gid": 1001},
])
PREPARED_IMAGES = {
    "prepared/demo": prepared_image([BASE_LAYER, UPDATE_LAYER]),
    "traversal/demo": prepared_image([tar([{"name": "../../host-escape", "body": b"bad"}])]),
    "hardlink/demo": prepared_image([tar([
        {"name": "safe", "body": b"safe"},
        {"name": "escape", "kind": "hardlink", "target": "../../host"},
    ])]),
    "duplicate/demo": prepared_image([tar([
        {"name": "same", "body": b"one"}, {"name": "same", "body": b"two"},
    ])]),
    "special/demo": prepared_image([tar([{"name": "dev/host", "kind": "char"}])]),
    "diffid/demo": prepared_image([tar([{"name": "bad", "body": b"bad"}])], bad_diffid=True),
    "whiteout/demo": prepared_image([tar([{"name": ".wh.bad", "body": b"not-empty"}])]),
    "bomb/demo": prepared_image([tar([{"name": "large", "body": b"x" * (2 * 1024 * 1024)}])]),
    "trailing/demo": prepared_image([tar([{"name": "safe", "body": b"safe"}])], trailing_gzip=True),
    "zstd/demo": prepared_image(
        [tar([{"name": "safe", "body": b"safe"}])],
        layer_media="application/vnd.oci.image.layer.v1.tar+zstd"),
}
PREPARED_BLOBS = {}
PREPARED_MANIFESTS = {}


def register_prepared():
    for _repo, _image in PREPARED_IMAGES.items():
        PREPARED_BLOBS.update(_image["blobs"])
        PREPARED_MANIFESTS[_image["manifest_desc"]["digest"]] = _image["manifest"]


# Repositories that require a registry login (W09B4 adds a real image).
PRIVATE_REPOS = ("private/demo", "private/busybox")


def add_busybox(path):
    """W07C: `tools/busybox` carries a static busybox as /bin/sh. W09B4:
    `private/busybox` is the same image behind the registry login."""
    PREPARED_IMAGES["tools/busybox"] = prepared_image([tar([
        {"name": "bin", "kind": "dir", "mode": 0o755},
        {"name": "bin/busybox", "body": Path(path).read_bytes(), "mode": 0o755},
        {"name": "bin/sh", "kind": "symlink", "target": "busybox"},
        {"name": "etc", "kind": "dir", "mode": 0o755},
        {"name": "etc/passwd", "body": b"root:x:0:0:root:/root:/bin/sh\n"},
        {"name": "tmp", "kind": "dir", "mode": 0o1777},
    ])])
    PREPARED_IMAGES["private/busybox"] = PREPARED_IMAGES["tools/busybox"]


register_prepared()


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
            expected = "Basic " + base64.b64encode(b"developer:" + PASSWORD).decode()
            query = parse_qs(parsed.query)
            if (self.headers.get("Authorization") != expected
                    or query.get("scope") not in [[f"repository:{name}:pull"] for name in PRIVATE_REPOS]):
                self.send(403, head=head); return
            self.send(200, encoded({"token": "fixture-token"}), "application/json", head=head)
            return

        parts = path.strip("/").split("/")
        if len(parts) < 5 or parts[0] != "v2": self.send(404, head=head); return
        repo = "/".join(parts[1:3]); category = parts[3]; selector = "/".join(parts[4:])
        if repo in PRIVATE_REPOS and self.headers.get("Authorization") != "Bearer fixture-token":
            realm = f"https://127.0.0.1:{self.state.registry_port}/token"
            challenge = f'Bearer realm="{realm}",service="koala-test",scope="repository:{repo}:pull"'
            self.send(401, headers={"WWW-Authenticate": challenge}, head=head); return

        if category == "manifests":
            if selector in ("latest", "v1"):
                choices = {
                    "unsupported/demo": UNSUPPORTED,
                    "malformed/demo": MALFORMED,
                    "mismatch/demo": MISMATCH,
                    "truncated/demo": TRUNCATED_INDEX,
                }
                body = PREPARED_IMAGES.get(repo, {}).get("index", choices.get(repo, INDEX))
            elif selector == MANIFEST_DESC["digest"]: body = MANIFEST
            elif selector == MISMATCH_DESC["digest"]: body = MANIFEST
            elif selector == TRUNCATED_MANIFEST_DESC["digest"]: body = TRUNCATED_MANIFEST
            elif selector in PREPARED_MANIFESTS: body = PREPARED_MANIFESTS[selector]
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
            if selector in PREPARED_BLOBS:
                body = PREPARED_BLOBS[selector]
                if any(selector == layer["digest"] for image in PREPARED_IMAGES.values()
                       for layer in image["layer_descs"]):
                    location = f"https://127.0.0.1:{self.state.content_port}/content/{selector}"
                    self.send(307, headers={"Location": location}, head=head); return
                self.send(200, body, "application/octet-stream", head=head); return
        self.send(404, head=head)


class ContentHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def do_HEAD(self): self.handle_request(True)
    def do_GET(self): self.handle_request(False)
    def handle_request(self, head):
        path = urlparse(self.path).path
        digest = path.removeprefix("/content/")
        if path == "/content/" + LAYER_DESC["digest"]:
            status, body = 200, LAYER
        elif digest in PREPARED_BLOBS:
            status, body = 200, PREPARED_BLOBS[digest]
        else:
            status, body = 404, b""
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers()
        if not head and body: self.wfile.write(body)
        self.server.state.log("content", self.command, path, status,
                              self.headers.get("Authorization"))


def server(handler, state, cert, key):
    instance = ThreadingHTTPServer(("127.0.0.1", 0), handler); instance.state = state
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(cert, key)
    instance.socket = context.wrap_socket(instance.socket, server_side=True)
    return instance


PASSWORD = b"c03-super-secret"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cert", required=True); parser.add_argument("--key", required=True)
    parser.add_argument("--ready", required=True); parser.add_argument("--audit", required=True)
    parser.add_argument("--busybox")
    # W09B4: a per-run password (a canary) instead of the fixed C03 one, read
    # from a file so it never appears in this process's arguments.
    parser.add_argument("--password-file")
    args = parser.parse_args()
    global PASSWORD
    if args.password_file:
        PASSWORD = Path(args.password_file).read_bytes().strip()
    if args.busybox:
        add_busybox(args.busybox)
        register_prepared()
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
        "prepared": {
            "manifestDigest": PREPARED_IMAGES["prepared/demo"]["manifest_desc"]["digest"],
            "configDigest": PREPARED_IMAGES["prepared/demo"]["config_desc"]["digest"],
            "layerDigests": [item["digest"] for item in PREPARED_IMAGES["prepared/demo"]["layer_descs"]],
            "diffIDs": PREPARED_IMAGES["prepared/demo"]["diffids"],
        },
    }
    Path(args.ready).write_text(json.dumps(metadata, sort_keys=True) + "\n")
    threading.Event().wait()


if __name__ == "__main__": main()
