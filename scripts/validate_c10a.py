#!/usr/bin/env python3
import base64
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition, message):
        if not condition:
            raise SystemExit(f"C10A validation failed: {message}")
        self.count += 1


def canonical(value):
    return json.dumps(
        value, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode()


def load_json(path):
    return json.loads(path.read_text())


def verify_signature(checks, public_key, bundle):
    manifest_path = bundle / "manifest.json"
    envelope_path = bundle / "signature.json"
    manifest_bytes = manifest_path.read_bytes()
    envelope_bytes = envelope_path.read_bytes()
    manifest = json.loads(manifest_bytes)
    envelope = json.loads(envelope_bytes)
    checks.require(canonical(manifest) == manifest_bytes, f"{bundle.name} manifest canonical")
    checks.require(canonical(envelope) == envelope_bytes, f"{bundle.name} envelope canonical")
    checks.require(
        hashlib.sha256(manifest_bytes).hexdigest() == envelope["payloadSHA256"],
        f"{bundle.name} payload hash",
    )
    signature = base64.b64decode(envelope["signatureBase64"], validate=True)
    checks.require(len(signature) == 64, f"{bundle.name} Ed25519 signature length")
    try:
        public_key.verify(signature, manifest_bytes)
        valid = True
    except Exception:
        valid = False
    checks.require(valid, f"{bundle.name} independent Ed25519 signature")
    return manifest


def verify_artifacts(checks, bundle, manifest):
    for descriptor in manifest["artifacts"]:
        path = bundle / "blobs" / "sha256" / descriptor["sha256"]
        status = path.lstat()
        checks.require(stat.S_ISREG(status.st_mode), f"{bundle.name} artifact regular")
        checks.require(status.st_mode & 0o077 == 0, f"{bundle.name} artifact private")
        data = path.read_bytes()
        checks.require(len(data) == descriptor["sizeBytes"], f"{bundle.name} artifact size")
        checks.require(
            hashlib.sha256(data).hexdigest() == descriptor["sha256"],
            f"{bundle.name} artifact digest",
        )


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: validate_c10a.py EVIDENCE")
    evidence = Path(sys.argv[1]).resolve()
    checks = Checks()
    store = evidence / "store"
    sha_root = store / "bundles" / "sha256"

    checks.require(evidence.is_dir(), "evidence directory")
    for directory in (store, store / "bundles", sha_root):
        status = directory.lstat()
        checks.require(stat.S_ISDIR(status.st_mode), f"{directory.name} directory")
        checks.require(status.st_mode & 0o777 == 0o700, f"{directory.name} mode 0700")

    public_raw = (evidence / "public.raw.hex").read_text().strip()
    public_bytes = bytes.fromhex(public_raw)
    checks.require(len(public_bytes) == 32, "Ed25519 public key length")
    public_key = Ed25519PublicKey.from_public_bytes(public_bytes)

    manifests = {}
    for character in "abcdef":
        digest = "sha256:" + character * 64
        bundle = sha_root / digest.removeprefix("sha256:")
        manifest = verify_signature(checks, public_key, bundle)
        checks.require(manifest["runtimeDigest"] == digest, f"{character} runtime identity")
        manifests[character] = manifest
    for character in "ab":
        verify_artifacts(checks, sha_root / (character * 64), manifests[character])

    verify_report = load_json(evidence / "verify-current.json")
    checks.require(verify_report["digest"] == "sha256:" + "a" * 64, "fixture digest")
    checks.require(verify_report["keyID"] == "task-key", "fixture key identity")
    checks.require(verify_report["profileFamily"] == "lean", "fixture profile")
    checks.require(
        sorted(item["role"] for item in verify_report["artifacts"])
        == ["base-filesystem", "init-filesystem", "kernel"],
        "fixture artifact roles",
    )
    for item in verify_report["artifacts"]:
        descriptor = next(
            value for value in manifests["a"]["artifacts"] if value["role"] == item["role"]
        )
        path = sha_root / ("a" * 64) / "blobs" / "sha256" / descriptor["sha256"]
        checks.require(item["inode"] == path.stat().st_ino, "fixture inode evidence")

    availability = load_json(evidence / "availability.json")
    checks.require(
        [entry["digest"] for entry in availability]
        == ["sha256:" + character * 64 for character in "bcdef"],
        "availability digest ordering",
    )
    expected = [
        ("compatible", None),
        ("rejected", "RUNTIME_INCOMPATIBLE_FILESYSTEM_BUILDER"),
        ("rejected", "RUNTIME_CORRUPT"),
        ("rejected", "RUNTIME_CORRUPT"),
        ("rejected", "RUNTIME_CORRUPT"),
    ]
    checks.require(
        [
            (entry["status"], entry.get("rejectionCode"))
            for entry in availability
        ] == expected,
        "availability statuses and stable codes",
    )
    checks.require(
        all("/" not in (entry.get("rejectionCode") or "") for entry in availability),
        "availability redacts paths",
    )

    checks.require(
        (evidence / "corrupt.error").read_text().strip() == "RUNTIME_CORRUPT",
        "corrupt artifact stable failure",
    )
    checks.require(
        (evidence / "untrusted.error").read_text().strip() == "RUNTIME_UNTRUSTED",
        "unknown key stable failure",
    )
    checks.require(
        (evidence / "symlink.error").read_text().strip() == "RUNTIME_CORRUPT",
        "symlink stable failure",
    )
    checks.require(
        (evidence / "mode.error").read_text().strip() == "RUNTIME_CORRUPT",
        "unsafe mode stable failure",
    )

    before = load_json(evidence / "inventory-before.json")
    after = load_json(evidence / "inventory-after.json")
    checks.require(before == after, "verification leaves bundle store unchanged")
    checks.require(not (evidence / "private.pem").exists(), "private signing key removed")

    print(json.dumps(
        {"checks": checks.count, "result": "passed"},
        sort_keys=True,
        separators=(",", ":"),
    ))


if __name__ == "__main__":
    main()
