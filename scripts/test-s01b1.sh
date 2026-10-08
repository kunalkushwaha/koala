#!/bin/bash
# S01B1: publication is bound by the real Go helper before ready, reported
# with actual ports through the Swift provider, released on close/kill, and
# all-or-nothing under collision. Go tests drive a real gVisor guest stack.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/s01b1/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c06/build"
BIN="$ROOT/.artifacts/s01b1/bin"
WORK="$(mktemp -d /tmp/koala-s01b1.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$EVIDENCE" "$BIN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c06/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c06/swiftpm-module-cache"
export GOCACHE="$ROOT/.artifacts/portable/go-cache"
export GOMODCACHE="$ROOT/.artifacts/portable/go-mod"

GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" vet ./... 2>&1 | tee "$EVIDENCE/go-vet.txt"
GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" test -count=1 -v ./... >"$EVIDENCE/go-test.txt" 2>&1
grep -E '^(ok|FAIL|---)' "$EVIDENCE/go-test.txt" | tee "$EVIDENCE/go-test-summary.txt"
GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' \
  -o "$BIN/koala-net" ./cmd/koala-net
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$BIN/koala-net" "$BIN/KoalaNet.app"
swift build --product koala-network-fixture --scratch-path "$BUILD" >"$EVIDENCE/swift-build.txt" 2>&1
FIXTURE="$BUILD/arm64-apple-macosx/debug/koala-network-fixture"
"$FIXTURE" published "$BIN/KoalaNet.app/Contents/MacOS/koala-net" "$WORK/published" \
  >"$EVIDENCE/published.json" 2>"$EVIDENCE/published.stderr"
cp -R "$WORK/published/diagnostics" "$EVIDENCE/helper-diagnostics"
# Independent of the fixture: every reported port is free again now.
python3 - "$EVIDENCE/published.json" >"$EVIDENCE/rebind.json" <<'PY'
import json, socket, sys
report = json.load(open(sys.argv[1]))
results = []
for entry in report["published"] + [{"protocol": "tcp", "hostAddress": "127.0.0.1",
                                      "hostPort": report["collision"]["freePort"], "label": "collision-free"}]:
    family = socket.AF_INET6 if ":" in entry["hostAddress"] else socket.AF_INET
    kind = socket.SOCK_STREAM if entry["protocol"] == "tcp" else socket.SOCK_DGRAM
    s = socket.socket(family, kind)
    try:
        s.bind((entry["hostAddress"], entry["hostPort"]))
        ok = True
    except OSError as error:
        ok = str(error)
    s.close()
    results.append({**entry, "rebound": ok})
json.dump(results, sys.stdout, indent=2)
PY
"$FIXTURE" compiled "$BIN/KoalaNet.app/Contents/MacOS/koala-net" "$WORK/compiled" \
  >"$EVIDENCE/compiled.json" 2>"$EVIDENCE/compiled.stderr"
python3 "$SCRIPT_DIR/validate_s01b1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
if [ "${S01B1_QUICK:-0}" != "1" ]; then
  swift test --scratch-path "$BUILD" --no-parallel 2>&1 | tee "$EVIDENCE/swift-test.txt" | tail -3
fi
bash "$SCRIPT_DIR/test-f10.sh" 2>&1 | tee "$EVIDENCE/f10.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
