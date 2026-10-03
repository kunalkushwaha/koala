#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c1/evidence/$STAMP"
BUILD="${KOALA_W03C1_BUILD:-$ROOT/.artifacts/w02c/build}"

mkdir -p "$EVIDENCE"
chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c1/swiftpm-module-cache"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaJobsTests --no-parallel 2>&1 | tee "$EVIDENCE/job-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaAPITests --no-parallel 2>&1 | tee "$EVIDENCE/api-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaCoreTests --no-parallel 2>&1 | tee "$EVIDENCE/core-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaManagerTests --no-parallel 2>&1 | tee "$EVIDENCE/manager-tests.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-ledger-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-job-ledger-fixture" \
  suite "$EVIDENCE/fixture"

python3 "$SCRIPT_DIR/validate_w03c1.py" "$EVIDENCE" "$ROOT" | \
  tee "$EVIDENCE/validator.stdout"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | \
  tee "$EVIDENCE/contract-check.txt"
"$SCRIPT_DIR/test-f10.sh" >"$EVIDENCE/f10-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03b.sh" >"$EVIDENCE/w03b-regression.txt" 2>&1
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"

bash -n "$SCRIPT_DIR/test-w03c1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c1/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
