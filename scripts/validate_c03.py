#!/usr/bin/env python3
"""Independent validator for C03 OCI and credential evidence."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import stat
import sys
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, condition, message):
        self.count += 1
        if not condition: raise AssertionError(message)


def load(path): return json.loads(path.read_text())
def status(root, name): return int((root / f"{name}.status").read_text())
def sha(path): return "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    if len(sys.argv) != 2: return 2
    root = Path(sys.argv[1]).resolve(); checks = Checks()
    metadata = load(root / "registry-metadata.json")

    checks.require(status(root, "login-create") == 201, "login handshake failed")
    create, replay = load(root / "login-create.json"), load(root / "login-replay.json")
    checks.require(create == replay, "metadata idempotency replay changed upload")
    checks.require(status(root, "upload") == 200
                   and load(root / "upload-status.json")["state"] == "completed",
                   "credential upload status not recoverable")
    checks.require(status(root, "upload-duplicate") == 409, "upload was not single-use")
    checks.require(status(root, "logout") == 204, "logout failed")

    private = load(root / "private-operation.json")
    one, two = load(root / "public-operation-one.json"), load(root / "public-operation-two.json")
    checks.require(private["state"] == "succeeded", "private pull failed")
    checks.require(one["state"] == two["state"] == "succeeded", "concurrent public pulls failed")
    checks.require(one["result"] == two["result"], "coalesced pulls resolved differently")
    for operation in (private, one, two):
        result = operation["result"]
        checks.require(result["manifestDigest"] == metadata["manifestDigest"], "manifest not pinned")
        checks.require(result["configDigest"] == metadata["configDigest"], "config not pinned")
        checks.require(result["layerDigests"] == [metadata["layerDigest"]], "layers not pinned")
        checks.require(result["platform"] == "linux/arm64", "wrong platform")

    expected = {
        "unsupported": "UNSUPPORTED_ARCHITECTURE",
        "malformed": "IMAGE_INCOMPATIBLE",
        "mismatch": "IMAGE_INCOMPATIBLE",
        "truncated": "IMAGE_INCOMPATIBLE",
    }
    for name, code in expected.items():
        operation = load(root / f"{name}-operation.json")
        checks.require(operation["state"] == "failed" and operation["errorCode"] == code,
                       f"{name} failure was not typed")

    offline = load(root / "offline.json")
    checks.require(status(root, "offline") == 200
                   and offline["manifestDigest"] == metadata["manifestDigest"],
                   "offline resolution failed")
    images = load(root / "images.json")["items"]
    checks.require(len(images) == 2, "cached reference list has failed pulls")

    audit = [json.loads(line) for line in (root / "registry-audit.jsonl").read_text().splitlines()]
    content = [item for item in audit if item["origin"] == "content"]
    checks.require(content and all(not item["authorizationPresent"] for item in content),
                   "authorization crossed registry origin")
    token = [item for item in audit if item["path"] == "/token"]
    checks.require(token and token[-1]["status"] == 200 and token[-1]["authorizationPresent"],
                   "scoped token exchange missing")
    public_latest = [item for item in audit
                     if item["path"] == "/v2/public/demo/manifests/v1"]
    checks.require(sum(item["method"] == "GET" for item in public_latest) == 1
                   and sum(item["method"] == "HEAD" for item in public_latest) == 1,
                   "concurrent pulls were not coalesced at the registry boundary")

    database = root / "work/state/state.sqlite3"
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        artifacts = connection.execute(
            "SELECT digest,relative_path,logical_bytes FROM artifacts ORDER BY digest").fetchall()
        checks.require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                       "state database integrity")
    finally: connection.close()
    # The truncated-image manifest is itself valid and may remain as a verified
    # orphan. Its bad layer must not replace the already verified layer, and no
    # reference record may make that partial image ready.
    checks.require(len(artifacts) == 4, "unexpected verified artifact set")
    for digest, relative, size in artifacts:
        path = root / "work/images" / relative
        checks.require(path.is_file() and path.stat().st_size == size and sha(path) == digest,
                       f"artifact verification failed: {digest}")
        checks.require(stat.S_IMODE(path.stat().st_mode) == 0o400, "artifact mode is not 0400")

    sentinel = b"c03-super-secret"
    scan_roots = [root / "work", root / "registry-audit.jsonl",
                  root / "fixture.stdout", root / "fixture.stderr",
                  root / "registry.stdout", root / "registry.stderr"]
    for candidate in scan_roots:
        paths = candidate.rglob("*") if candidate.is_dir() else [candidate]
        for path in paths:
            if path.is_file():
                checks.require(sentinel not in path.read_bytes(), f"secret leaked into {path}")

    result = {
        "status": "ok", "schemaVersion": 1, "checks": checks.count,
        "manifestDigest": metadata["manifestDigest"], "artifactCount": len(artifacts),
    }
    (root / "validation.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, sort_keys=True)); return 0


if __name__ == "__main__":
    try: raise SystemExit(main())
    except (AssertionError, KeyError, ValueError, sqlite3.DatabaseError) as error:
        print(f"C03 validation failed: {error}", file=sys.stderr); raise SystemExit(1)
