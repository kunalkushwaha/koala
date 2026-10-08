#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c06/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c06/build"
BIN="$EVIDENCE/bin"
WORK="$EVIDENCE/work"
mkdir -p "$BIN" "$WORK"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c06/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c06/swiftpm-module-cache"
export GOCACHE="$ROOT/.artifacts/c06/go-cache"

swift test --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/swift-test.txt"
GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" test ./... 2>&1 | tee "$EVIDENCE/go-test.txt"
GOFLAGS=-mod=readonly go -C "$ROOT/NetworkHelper" build -trimpath \
  -ldflags '-s -w' -o "$BIN/koala-net" ./cmd/koala-net
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$BIN/koala-net" "$BIN/KoalaNet.app" >"$EVIDENCE/codesign.stdout" 2>"$EVIDENCE/codesign.stderr"
codesign --verify --strict --verbose=2 "$BIN/KoalaNet.app/Contents/MacOS/koala-net" \
  >"$EVIDENCE/codesign-verify.stdout" 2>"$EVIDENCE/codesign-verify.stderr"
swift build --product koala-network-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
FIXTURE="$BUILD/arm64-apple-macosx/debug/koala-network-fixture"
"$FIXTURE" suite "$BIN/KoalaNet.app/Contents/MacOS/koala-net" "$WORK" >"$EVIDENCE/report.json" \
  2>"$EVIDENCE/fixture.stderr"

python3 "$SCRIPT_DIR/validate_c06.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
go version >"$EVIDENCE/go-version.txt"
shasum -a 256 "$BIN/KoalaNet.app/Contents/MacOS/koala-net" >"$EVIDENCE/helper-sha256.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
