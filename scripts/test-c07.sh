#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c07/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c07/build"
BIN="$EVIDENCE/bin"
WORK="$EVIDENCE/work"
F02="${KOALA_F02_RUNTIME:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_RUNTIME:-$ROOT/.artifacts/f08/runtime}"
mkdir -p "$BIN" "$WORK"
chmod 700 "$EVIDENCE" "$WORK"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c07/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c07/swiftpm-module-cache"

TEST_CONCURRENCY=()
if [ "${KOALA_TEST_SERIAL:-0}" = "1" ]; then
  TEST_CONCURRENCY=(--no-parallel)
fi
swift test --scratch-path "$BUILD" "${TEST_CONCURRENCY[@]}" 2>&1 | \
  tee "$EVIDENCE/swift-test.txt"
swift build --product koala-worker-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
cp "$BUILD/arm64-apple-macosx/debug/koala-worker-fixture" "$BIN/koala-worker-fixture"
codesign --force --sign - --timestamp=none \
  --identifier dev.koala.worker-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" \
  "$BIN/koala-worker-fixture" \
  >"$EVIDENCE/codesign.stdout" 2>"$EVIDENCE/codesign.stderr"
codesign --verify --strict --verbose=2 "$BIN/koala-worker-fixture" \
  >"$EVIDENCE/codesign-verify.stdout" 2>"$EVIDENCE/codesign-verify.stderr"
codesign -d --entitlements :- "$BIN/koala-worker-fixture" \
  >"$EVIDENCE/entitlements.plist" 2>"$EVIDENCE/entitlements.stderr"

"$BIN/koala-worker-fixture" suite "$F02" "$F08" "$WORK" \
  >"$EVIDENCE/report.json" 2>"$EVIDENCE/fixture.stderr"

python3 "$SCRIPT_DIR/validate_c07.py" "$EVIDENCE" "$F02" "$F08" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
shasum -a 256 "$BIN/koala-worker-fixture" >"$EVIDENCE/fixture-sha256.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.ext4' -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
