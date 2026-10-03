#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w01b/evidence/$STAMP"
BUILD="$ROOT/.artifacts/w01b/build"

mkdir -p "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w01b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w01b/swiftpm-module-cache"

"$SCRIPT_DIR/test-f10.sh" 2>&1 | tee "$EVIDENCE/f10.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaExecutionTests 2>&1 | tee "$EVIDENCE/execution-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaConfigurationTests 2>&1 | tee "$EVIDENCE/configuration-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaCoreTests 2>&1 | tee "$EVIDENCE/core-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaImageTests 2>&1 | tee "$EVIDENCE/image-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaManagerTests 2>&1 | tee "$EVIDENCE/manager-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaWorkerTests 2>&1 | tee "$EVIDENCE/worker-tests.txt"
swift build --disable-sandbox --scratch-path "$BUILD" -c release \
  --target KoalaExecution 2>&1 | tee "$EVIDENCE/release-build.txt"
swift build --disable-sandbox --scratch-path "$BUILD" \
  --product koala-execution-fixture 2>&1 | tee "$EVIDENCE/ledger-build.txt"
"$BUILD/arm64-apple-macosx/debug/koala-execution-fixture" \
  suite "$EVIDENCE/ledger"
swift test --disable-sandbox --scratch-path "$BUILD" --no-parallel \
  2>&1 | tee "$EVIDENCE/full-swift-test.txt"

python3 "$SCRIPT_DIR/validate_w01b.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
bash -n "$SCRIPT_DIR/test-w01b.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w01b/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w01b.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' > "$EVIDENCE/static-checks.txt"
sw_vers > "$EVIDENCE/sw-vers.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
