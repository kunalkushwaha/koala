#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03b/evidence/$STAMP"
BUILD="${KOALA_W03B_BUILD:-$ROOT/.artifacts/w02c/build}"

mkdir -p "$EVIDENCE"
chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03b/swiftpm-module-cache"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter CleanupStateTests --no-parallel 2>&1 | tee "$EVIDENCE/core-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter JobCleanupCoordinatorTests --no-parallel 2>&1 | tee "$EVIDENCE/runtime-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaStorageTests --no-parallel 2>&1 | tee "$EVIDENCE/storage-tests.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-cleanup-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-cleanup-fixture" \
  suite "$EVIDENCE/fixture"

python3 "$SCRIPT_DIR/validate_w03b.py" "$EVIDENCE" "$ROOT" | \
  tee "$EVIDENCE/validator.stdout"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | \
  tee "$EVIDENCE/contract-check.txt"

"$SCRIPT_DIR/test-c01.sh" >"$EVIDENCE/c01-regression.txt" 2>&1
"$SCRIPT_DIR/test-c05.sh" >"$EVIDENCE/c05-regression.txt" 2>&1
"$SCRIPT_DIR/test-c09c.sh" >"$EVIDENCE/c09c-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03a.sh" >"$EVIDENCE/w03a-regression.txt" 2>&1
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"

bash -n "$SCRIPT_DIR/test-w03b.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03b/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03b.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
