#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F01_OUT:-$ROOT/.artifacts/f01}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Integration check requires macOS; refusing to skip" >&2
  exit 1
fi
if [ "$(uname -m)" != "arm64" ]; then
  echo "Integration check requires Apple silicon arm64; refusing to skip" >&2
  exit 1
fi
MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [ "$MACOS_MAJOR" -lt 26 ]; then
  echo "Integration check requires macOS 26 or newer; refusing to skip" >&2
  exit 1
fi

KOALA_F01_OUT="$OUTPUT_ROOT" "$ROOT/scripts/build.sh"
file "$OUTPUT_ROOT/bin/koala-harness" "$OUTPUT_ROOT/bin/koala-net-stub" | tee "$OUTPUT_ROOT/manifests/file.txt"
codesign --verify --strict --verbose=4 "$OUTPUT_ROOT/bin/koala-harness"
codesign -d --verbose=4 "$OUTPUT_ROOT/bin/koala-harness" 2> "$OUTPUT_ROOT/manifests/codesign.txt"
"$OUTPUT_ROOT/bin/koala-harness" self-test > "$OUTPUT_ROOT/manifests/swift-self-test.json"
"$OUTPUT_ROOT/bin/koala-net-stub" --self-test > "$OUTPUT_ROOT/manifests/go-self-test.json"

python3 - "$OUTPUT_ROOT" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
host = json.loads((root / "manifests" / "host.json").read_text())
swift_test = json.loads((root / "manifests" / "swift-self-test.json").read_text())
go_test = json.loads((root / "manifests" / "go-self-test.json").read_text())
assert host["operatingSystem"]["architecture"] == "arm64"
assert int(host["operatingSystem"]["version"].split(".")[0]) >= 26
assert host["virtualization"]["frameworkLoadable"] is True
assert swift_test["status"] == "ok"
assert go_test["status"] == "ok"
assert go_test["goos"] == "darwin" and go_test["goarch"] == "arm64"
print("Integration artifact inspection passed")
PY

echo "Integration checks passed: $OUTPUT_ROOT"
