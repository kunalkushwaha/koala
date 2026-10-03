#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w02b/evidence/$STAMP"
BUILD="$ROOT/.build"

mkdir -p "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w02b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w02b/swiftpm-module-cache"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel --filter WebSocketTransportTests 2>&1 \
  | tee "$EVIDENCE/websocket-wire-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel --filter workerStreamClient 2>&1 \
  | tee "$EVIDENCE/worker-bridge-tests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --target KoalaExecution 2>&1 | tee "$EVIDENCE/release-build.txt"

python3 "$SCRIPT_DIR/validate_w02b.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
bash -n "$SCRIPT_DIR/test-w02b.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w02b/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w02b.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' > "$EVIDENCE/static-checks.txt"
sw_vers > "$EVIDENCE/sw-vers.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
