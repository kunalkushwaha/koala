#!/bin/bash
# S01A2: compiled network policies are accepted and activated by the real Go
# helper; refusals happen in the Swift compiler before any helper starts.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/s01a2/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c06/build"
BIN="$ROOT/.artifacts/s01a2/bin"
WORK="$(mktemp -d /tmp/koala-s01a2.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$EVIDENCE" "$BIN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c06/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c06/swiftpm-module-cache"
export GOCACHE="$ROOT/.artifacts/portable/go-cache"
export GOMODCACHE="$ROOT/.artifacts/portable/go-mod"

GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" test ./... 2>&1 | tee "$EVIDENCE/go-test.txt"
GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' \
  -o "$BIN/koala-net" ./cmd/koala-net
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$BIN/koala-net" "$BIN/KoalaNet.app"
swift build --product koala-network-fixture --scratch-path "$BUILD" >"$EVIDENCE/swift-build.txt" 2>&1
"$BUILD/arm64-apple-macosx/debug/koala-network-fixture" compiled "$BIN/KoalaNet.app/Contents/MacOS/koala-net" "$WORK" \
  >"$EVIDENCE/report.json" 2>"$EVIDENCE/fixture.stderr"
python3 "$SCRIPT_DIR/validate_s01a2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --scratch-path "$BUILD" --no-parallel 2>&1 | tee "$EVIDENCE/swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
