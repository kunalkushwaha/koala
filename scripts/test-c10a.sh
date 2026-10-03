#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

swift test --disable-sandbox --filter KoalaRuntimeBundleTests
swift build -c release --disable-sandbox --product koala-runtime-bundle-fixture
BIN_DIR="$(swift build -c release --disable-sandbox --show-bin-path)"
FIXTURE="$BIN_DIR/koala-runtime-bundle-fixture"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$REPO_ROOT/.artifacts/c10a/evidence/$STAMP-$RUN_ID"
mkdir -p "$EVIDENCE"
chmod 700 "$REPO_ROOT/.artifacts/c10a" "$REPO_ROOT/.artifacts/c10a/evidence" "$EVIDENCE" 2>/dev/null || true

python3 - "$EVIDENCE" <<'PY'
import base64
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

evidence = Path(sys.argv[1])
store = evidence / "store"
sha_root = store / "bundles" / "sha256"
for directory in (store, store / "bundles", sha_root):
    directory.mkdir()
    directory.chmod(0o700)

private_key = Ed25519PrivateKey.generate()
public_raw = private_key.public_key().public_bytes(
    encoding=serialization.Encoding.Raw,
    format=serialization.PublicFormat.Raw,
)
(evidence / "public.raw.hex").write_text(public_raw.hex() + "\n")
(evidence / "public.raw.hex").chmod(0o600)


def canonical(value):
    return json.dumps(
        value, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode()


def write_private(path, data):
    path.write_bytes(data)
    path.chmod(0o600)


def create_bundle(character, builder="builder-v1"):
    digest = "sha256:" + character * 64
    bundle = sha_root / (character * 64)
    blobs = bundle / "blobs" / "sha256"
    for directory in (bundle, bundle / "blobs", blobs):
        directory.mkdir()
        directory.chmod(0o700)
    artifacts = []
    for index, role in enumerate(("kernel", "init-filesystem", "base-filesystem")):
        data = f"{character}-{index}-{role}".encode()
        digest_hex = hashlib.sha256(data).hexdigest()
        write_private(blobs / digest_hex, data)
        artifacts.append({
            "role": role,
            "sha256": digest_hex,
            "sizeBytes": len(data),
        })
    manifest = {
        "artifacts": artifacts,
        "deviceProfileMajor": 1,
        "filesystemBuilder": builder,
        "koalaGuestProtocol": {
            "maximum": {"major": 1, "minor": 0},
            "minimum": {"major": 1, "minor": 0},
            "transcriptSHA256": "1" * 64,
        },
        "operations": ["prepare", "exec", "ping", "shutdown"],
        "platform": "linux/arm64",
        "profileFamily": "lean",
        "runtimeDigest": digest,
        "sandboxCompatibility": {
            "requiresProfileDigest": True,
            "workerMechanism": "seatbelt-per-run",
        },
        "schemaVersion": 1,
        "upstreamAdapter": {
            "artifactDigest": "sha256:" + "2" * 64,
            "commit": "a" * 40,
            "evidenceSHA256": "3" * 64,
            "kind": "apple-containerization-v3",
            "port": 1024,
            "service": "com.apple.containerization.sandbox.v3",
        },
    }
    manifest_bytes = canonical(manifest)
    write_private(bundle / "manifest.json", manifest_bytes)
    envelope = {
        "algorithm": "ed25519",
        "keyId": "task-key",
        "payloadSHA256": hashlib.sha256(manifest_bytes).hexdigest(),
        "schemaVersion": 1,
        "signatureBase64": base64.b64encode(
            private_key.sign(manifest_bytes)
        ).decode(),
    }
    write_private(bundle / "signature.json", canonical(envelope))


for character in "abcdef":
    create_bundle(character, "other-builder" if character == "c" else "builder-v1")

# Signed bundle d has corrupted content.
d_manifest = json.loads((sha_root / ("d" * 64) / "manifest.json").read_bytes())
d_blob = sha_root / ("d" * 64) / "blobs" / "sha256" / d_manifest["artifacts"][0]["sha256"]
write_private(d_blob, b"tampered")

# Signed bundle e replaces one declared blob with a symlink.
e_manifest = json.loads((sha_root / ("e" * 64) / "manifest.json").read_bytes())
a_manifest = json.loads((sha_root / ("a" * 64) / "manifest.json").read_bytes())
e_blob = sha_root / ("e" * 64) / "blobs" / "sha256" / e_manifest["artifacts"][0]["sha256"]
a_blob = sha_root / ("a" * 64) / "blobs" / "sha256" / a_manifest["artifacts"][0]["sha256"]
e_blob.unlink()
e_blob.symlink_to(a_blob)

# Signed bundle f has one group-readable blob.
f_manifest = json.loads((sha_root / ("f" * 64) / "manifest.json").read_bytes())
f_blob = sha_root / ("f" * 64) / "blobs" / "sha256" / f_manifest["artifacts"][0]["sha256"]
f_blob.chmod(0o640)


def inventory(root):
    result = []
    for current, directories, files in os.walk(root, followlinks=False):
        base = Path(current)
        for name in sorted(directories + files):
            path = base / name
            status = path.lstat()
            item = {
                "path": str(path.relative_to(root)),
                "mode": stat.S_IMODE(status.st_mode),
                "size": status.st_size,
                "type": (
                    "symlink" if stat.S_ISLNK(status.st_mode)
                    else "directory" if stat.S_ISDIR(status.st_mode)
                    else "file" if stat.S_ISREG(status.st_mode)
                    else "other"
                ),
            }
            if item["type"] == "file":
                item["sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
            elif item["type"] == "symlink":
                item["target"] = os.readlink(path)
            result.append(item)
    return sorted(result, key=lambda item: item["path"])

(evidence / "inventory-before.json").write_bytes(canonical(inventory(store)))
(evidence / "inventory-before.json").chmod(0o600)
PY

PUBLIC_KEY="$(cat "$EVIDENCE/public.raw.hex")"
CURRENT="sha256:$(printf 'a%.0s' {1..64})"
CORRUPT="sha256:$(printf 'd%.0s' {1..64})"
SYMLINK="sha256:$(printf 'e%.0s' {1..64})"
MODE="sha256:$(printf 'f%.0s' {1..64})"

"$FIXTURE" verify "$EVIDENCE/store" "$CURRENT" task-key "$PUBLIC_KEY" > "$EVIDENCE/verify-current.json"
"$FIXTURE" availability "$EVIDENCE/store" "$CURRENT" lean task-key "$PUBLIC_KEY" "" "" > "$EVIDENCE/availability.json"

if "$FIXTURE" verify "$EVIDENCE/store" "$CORRUPT" task-key "$PUBLIC_KEY" >/dev/null 2>"$EVIDENCE/corrupt.error"; then
    echo "corrupt bundle unexpectedly verified" >&2
    exit 1
fi
if "$FIXTURE" verify "$EVIDENCE/store" "$CURRENT" unknown "$PUBLIC_KEY" >/dev/null 2>"$EVIDENCE/untrusted.error"; then
    echo "unknown key unexpectedly verified" >&2
    exit 1
fi
if "$FIXTURE" verify "$EVIDENCE/store" "$SYMLINK" task-key "$PUBLIC_KEY" >/dev/null 2>"$EVIDENCE/symlink.error"; then
    echo "symlink bundle unexpectedly verified" >&2
    exit 1
fi
if "$FIXTURE" verify "$EVIDENCE/store" "$MODE" task-key "$PUBLIC_KEY" >/dev/null 2>"$EVIDENCE/mode.error"; then
    echo "unsafe-mode bundle unexpectedly verified" >&2
    exit 1
fi

python3 - "$EVIDENCE" <<'PY'
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
store = evidence / "store"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def inventory(root):
    result = []
    for current, directories, files in os.walk(root, followlinks=False):
        base = Path(current)
        for name in sorted(directories + files):
            path = base / name
            status = path.lstat()
            item = {
                "path": str(path.relative_to(root)),
                "mode": stat.S_IMODE(status.st_mode),
                "size": status.st_size,
                "type": (
                    "symlink" if stat.S_ISLNK(status.st_mode)
                    else "directory" if stat.S_ISDIR(status.st_mode)
                    else "file" if stat.S_ISREG(status.st_mode)
                    else "other"
                ),
            }
            if item["type"] == "file":
                item["sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
            elif item["type"] == "symlink":
                item["target"] = os.readlink(path)
            result.append(item)
    return sorted(result, key=lambda item: item["path"])

(evidence / "inventory-after.json").write_bytes(canonical(inventory(store)))
(evidence / "inventory-after.json").chmod(0o600)
PY

python3 scripts/validate_c10a.py "$EVIDENCE" | tee "$EVIDENCE/validation.json"

(
    cd "$EVIDENCE"
    find . -type f ! -name sha256-manifest.txt -print0 |
        sort -z |
        xargs -0 shasum -a 256 > sha256-manifest.txt
)
chmod 600 "$EVIDENCE"/*.json "$EVIDENCE"/*.error "$EVIDENCE"/sha256-manifest.txt
printf '%s\n' "$EVIDENCE"
