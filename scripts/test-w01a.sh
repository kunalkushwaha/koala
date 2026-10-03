#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w01a/evidence/$STAMP"
BUILD="$ROOT/.artifacts/w01a/build"

mkdir -p "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w01a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w01a/swiftpm-module-cache"

swift test --disable-sandbox --scratch-path "$BUILD" --filter KoalaCoreTests 2>&1 | \
  tee "$EVIDENCE/core-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" --filter execution 2>&1 | \
  tee "$EVIDENCE/execution-tests.txt"
swift build --disable-sandbox --scratch-path "$BUILD" -c release \
  --product koala-execution-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-execution-fixture" suite "$EVIDENCE/fixture"
cp "$EVIDENCE/fixture/report.json" "$EVIDENCE/report.json"
python3 "$SCRIPT_DIR/validate_w01a.py" "$EVIDENCE" "$ROOT" | \
  tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --scratch-path "$BUILD" --no-parallel 2>&1 | \
  tee "$EVIDENCE/full-swift-test.txt"
bash -n "$SCRIPT_DIR/test-w01a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w01a/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w01a.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' > "$EVIDENCE/static-checks.txt"
sw_vers > "$EVIDENCE/sw-vers.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
