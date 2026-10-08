#!/bin/bash
# S01C1: the host route monitor's scan against the live kernel table
# (netstat/ifconfig, independently), real-helper route transitions under the
# session table, and the Go session-level reclassification test.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/s01c1/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c06/build"
BIN="$ROOT/.artifacts/s01c1/bin"
WORK="$(mktemp -d /tmp/koala-s01c1.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$EVIDENCE" "$BIN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c06/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c06/swiftpm-module-cache"
export GOCACHE="$ROOT/.artifacts/portable/go-cache"
export GOMODCACHE="$ROOT/.artifacts/portable/go-mod"

GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" test -count=1 -v -run 'TestRouteTransitions|TestRouteUncertainty|TestResumeFailsClosed' \
  ./internal/session ./internal/policy >"$EVIDENCE/go-route-tests.txt" 2>&1
grep -E '^(ok|FAIL|--- )' "$EVIDENCE/go-route-tests.txt" | tee "$EVIDENCE/go-route-tests-summary.txt"
GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$BIN/koala-net" ./cmd/koala-net
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$BIN/koala-net" "$BIN/KoalaNet.app"
swift build --product koala-network-fixture --scratch-path "$BUILD" >"$EVIDENCE/swift-build.txt" 2>&1
FIXTURE="$BUILD/arm64-apple-macosx/debug/koala-network-fixture"

# The scan, bracketed by independent reads of the same kernel state.
netstat -rn -f inet >"$EVIDENCE/netstat-before.txt"
ifconfig >"$EVIDENCE/ifconfig-before.txt"
"$FIXTURE" routes-snapshot >"$EVIDENCE/routes-snapshot.json"
netstat -rn -f inet >"$EVIDENCE/netstat-after.txt"
ifconfig >"$EVIDENCE/ifconfig-after.txt"

"$FIXTURE" routes "$BIN/KoalaNet.app/Contents/MacOS/koala-net" "$WORK/routes" >"$EVIDENCE/routes.json" 2>"$EVIDENCE/routes.stderr"
pgrep -f -- "$BIN/KoalaNet.app/Contents/MacOS/koala-net --production" >"$EVIDENCE/helpers-after.txt" || true

python3 "$SCRIPT_DIR/validate_s01c1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
