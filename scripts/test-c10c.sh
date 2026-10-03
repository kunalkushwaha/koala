#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${1:-$ROOT/.artifacts/f02/runtime}"
F08="${2:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c10c/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c09c/build"
STAGING="$ROOT/.artifacts/c10c/r/${TOKEN:0:8}"
BIN="$STAGING/koala-runtime-resolver-fixture"

mkdir -p "$ROOT/.artifacts/c10c/evidence" "$STAGING"
chmod 700 "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c10c/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c10c/swiftpm-module-cache"

test -f "$F02/vmlinux.container"
test -f "$F02/init.ext4"
test -f "$F02/base.ext4"
test -f "$F02/writable.ext4"
test -f "$F08/vmlinux.container"
test -f "$F08/root-8192.ext4"
test -f "$F08/package-lock.txt"

swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaRuntimeTests --no-parallel 2>&1 | \
  tee "$ROOT/.artifacts/c10c/runtime-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaWorkerTests --no-parallel 2>&1 | \
  tee "$ROOT/.artifacts/c10c/worker-tests.txt"
swift build --disable-sandbox --scratch-path "$BUILD" -c release \
  --product koala-runtime-resolver-fixture 2>&1 | \
  tee "$ROOT/.artifacts/c10c/release-build.txt"
cp "$BUILD/arm64-apple-macosx/release/koala-runtime-resolver-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.runtime-resolver-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN"

"$BIN" suite --root "$EVIDENCE" --f02 "$F02" --f08="$F08" | \
  tee "$ROOT/.artifacts/c10c/fixture-report.txt"
cp "$ROOT/.artifacts/c10c/runtime-tests.txt" "$EVIDENCE/runtime-tests.txt"
cp "$ROOT/.artifacts/c10c/worker-tests.txt" "$EVIDENCE/worker-tests.txt"
cp "$ROOT/.artifacts/c10c/release-build.txt" "$EVIDENCE/release-build.txt"
cp "$ROOT/.artifacts/c10c/fixture-report.txt" "$EVIDENCE/fixture-report.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" \
  2>"$EVIDENCE/codesign-display.txt"
python3 "$SCRIPT_DIR/validate_c10c.py" "$EVIDENCE" "$ROOT" | \
  tee "$EVIDENCE/validator.stdout"
sqlite3 "$EVIDENCE/state/state.sqlite3" \
  "pragma integrity_check; pragma foreign_key_check;" >"$EVIDENCE/sqlite-check.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
