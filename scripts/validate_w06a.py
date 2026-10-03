#!/usr/bin/env python3
"""Independent evidence validator for W06A named-secret storage and API behavior."""

from __future__ import annotations

import hashlib
import json
import sqlite3
import sys
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, condition, message):
        self.count += 1
        if not condition: raise AssertionError(message)


def load(path): return json.loads(path.read_text())
def status(root, name): return int((root / f"{name}.status").read_text())


def main():
    if len(sys.argv) != 5: return 2
    repository = Path(sys.argv[1]).resolve()
    evidence = Path(sys.argv[2]).resolve()
    secrets = [Path(value).read_bytes() for value in sys.argv[3:]]
    digests = [hashlib.sha256(value).hexdigest().encode() for value in secrets]
    checks = Checks()

    upload = load(evidence / "upload.json")
    metadata = load(evidence / "metadata.json")
    lost = load(evidence / "lost-receipt-metadata.json")
    stable = load(evidence / "stable-replace.json")
    restarted = load(evidence / "restarted-metadata.json")
    direct = load(evidence / "direct-check.json")
    allowed = {"name", "version", "updatedAt", "byteCount"}
    for name, document in (("upload", upload), ("metadata", metadata), ("lost", lost),
                           ("stable", stable), ("restarted", restarted), ("direct", direct)):
        checks.require(set(document) == allowed, f"{name} exposed fields beyond metadata")
    checks.require(status(evidence, "upload") == 200 and upload == metadata,
                   "upload metadata was not recoverable")
    checks.require(lost["version"] != upload["version"], "replacement did not change version")
    checks.require(stable == restarted == direct, "restart/direct Keychain metadata differs")
    checks.require(stable["byteCount"] == len(secrets[1]), "replacement byte count differs")

    for name in ("invalid-content-type", "query-rejected", "encoding-rejected",
                 "idempotency-rejected", "invalid-name"):
        checks.require(status(evidence, name) == 400, f"{name} was accepted")
    checks.require(status(evidence, "empty") == 413, "empty value was accepted")
    checks.require(status(evidence, "oversized") == 413, "oversized value was accepted")
    checks.require(status(evidence, "lock") == 204, "test Keychain did not lock")
    denied = load(evidence / "denied.json")
    checks.require(status(evidence, "denied") == 500
                   and denied["error"]["code"] == "SECRET_STORE_UNAVAILABLE",
                   "Keychain denial was not deterministic")
    unauthorized = load(evidence / "unauthorized.json")
    checks.require(status(evidence, "unauthorized") == 403
                   and unauthorized["error"]["code"] == "UNAUTHORIZED_PEER",
                   "wrong local peer was not rejected")
    checks.require(status(evidence, "delete") == status(evidence, "delete-again") == 204,
                   "delete was not idempotent")
    checks.require(status(evidence, "deleted-after-restart") == 404,
                   "deletion did not survive restart")

    named = (evidence / "named-keychain.txt").read_text()
    checks.require("dev.koala.guest-secret.v1" in named, "named service absent from Keychain")
    checks.require((evidence / "registry-keychain.status").read_text().strip() != "0",
                   "registry service unexpectedly resolved named secret")

    database = evidence / "work/state/state.sqlite3"
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        checks.require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                       "state database integrity failed")
    finally: connection.close()

    scan_paths = list((evidence / "work").rglob("*"))
    scan_paths += [path for path in evidence.iterdir() if path.is_file()]
    scan_paths += list((repository / "docs/tasks").glob("*.md"))
    for path in scan_paths:
        if not path.is_file() or path.name == "sha256-manifest.txt": continue
        content = path.read_bytes()
        for value, digest in zip(secrets, digests):
            checks.require(value not in content, f"secret bytes persisted in {path}")
            checks.require(digest not in content.lower(), f"secret digest persisted in {path}")

    result = {"status": "ok", "schemaVersion": 1, "checks": checks.count}
    (evidence / "validation.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    try: raise SystemExit(main())
    except (AssertionError, KeyError, ValueError, sqlite3.DatabaseError) as error:
        print(f"W06A validation failed: {error}", file=sys.stderr)
        raise SystemExit(1)
