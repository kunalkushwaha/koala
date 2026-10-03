#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w02a/evidence/$STAMP"
BUILD="$ROOT/.build"

mkdir -p "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w02a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w02a/swiftpm-module-cache"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter stream 2>&1 | tee "$EVIDENCE/stream-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaWorkerTests 2>&1 | tee "$EVIDENCE/worker-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaRuntimeTests 2>&1 | tee "$EVIDENCE/runtime-tests.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --target KoalaWorker 2>&1 | tee "$EVIDENCE/release-build.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --product koala-stream-fixture 2>&1 | tee "$EVIDENCE/fixture-build.txt"
"$BUILD/arm64-apple-macosx/debug/koala-stream-fixture" > "$EVIDENCE/fixture.json"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"

python3 "$SCRIPT_DIR/validate_w02a.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
bash -n "$SCRIPT_DIR/test-w02a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w02a/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w02a.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' > "$EVIDENCE/static-checks.txt"
sw_vers > "$EVIDENCE/sw-vers.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
