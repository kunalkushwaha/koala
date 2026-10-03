#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c2b1/evidence/$STAMP"
BUILD="${KOALA_W03C2C2B1_BUILD:-$ROOT/.artifacts/w02c/build}"

mkdir -p "$EVIDENCE"
chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c2b1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c2b1/swiftpm-module-cache"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter ProductionVolume --no-parallel 2>&1 | tee "$EVIDENCE/ProductionVolumeTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter productionBackend --no-parallel 2>&1 | tee "$EVIDENCE/ProductionBackendTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter CatalogProductionJob --no-parallel 2>&1 | tee "$EVIDENCE/CatalogResolverTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter RuntimeResolver --no-parallel 2>&1 | tee "$EVIDENCE/RuntimeResolverTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter volumeLaunchPlan --no-parallel 2>&1 | tee "$EVIDENCE/WorkerVolumeTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter semanticPathsMountsAndDaemonBudgetsFailClosed --no-parallel 2>&1 | \
  tee "$EVIDENCE/ConfigurationVolumeTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter cleanupDeletesPrivateDiskAndPreservesNamedVolumeAndHistory \
  --no-parallel 2>&1 | tee "$EVIDENCE/CleanupVolumeTests.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-volume-binding-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-volume-binding-fixture" \
  suite "$EVIDENCE/fixture" | tee "$EVIDENCE/fixture.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c2b1.py" "$EVIDENCE" | \
  tee "$EVIDENCE/validator.stdout"

export KOALA_TEST_SERIAL=1
"$SCRIPT_DIR/test-c05.sh" >"$EVIDENCE/c05-regression.txt" 2>&1
"$SCRIPT_DIR/test-c07.sh" >"$EVIDENCE/c07-regression.txt" 2>&1
"$SCRIPT_DIR/test-c10c.sh" >"$EVIDENCE/c10c-regression.txt" 2>&1

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | \
  tee "$EVIDENCE/contract-check.txt"

bash -n "$SCRIPT_DIR/test-w03c2c2b1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c2b1/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c2b1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
