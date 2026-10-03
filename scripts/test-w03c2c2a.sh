#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c2a/evidence/$STAMP"
BUILD="${KOALA_W03C2C2A_BUILD:-$ROOT/.artifacts/w02c/build}"

mkdir -p "$EVIDENCE"
chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c2a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c2a/swiftpm-module-cache"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter CatalogEntry --no-parallel 2>&1 | tee "$EVIDENCE/CatalogEntryTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter CatalogProductionJob --no-parallel 2>&1 | tee "$EVIDENCE/CatalogResolverTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter catalogTemplate --no-parallel 2>&1 | tee "$EVIDENCE/CatalogStorageTests.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-catalog-root-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-catalog-root-fixture" \
  suite "$EVIDENCE/fixture" | tee "$EVIDENCE/fixture.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c2a.py" "$EVIDENCE" | \
  tee "$EVIDENCE/validator.stdout"

"$SCRIPT_DIR/test-c04.sh" >"$EVIDENCE/c04-regression.txt" 2>&1
"$SCRIPT_DIR/test-c05.sh" >"$EVIDENCE/c05-regression.txt" 2>&1
"$SCRIPT_DIR/test-c08.sh" >"$EVIDENCE/c08-regression.txt" 2>&1
"$SCRIPT_DIR/test-c10c.sh" >"$EVIDENCE/c10c-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03b.sh" >"$EVIDENCE/w03b-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03c2b.sh" >"$EVIDENCE/w03c2b-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03c2c1.sh" >"$EVIDENCE/w03c2c1-regression.txt" 2>&1

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | \
  tee "$EVIDENCE/contract-check.txt"

bash -n "$SCRIPT_DIR/test-w03c2c2a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c2a/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c2a.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
