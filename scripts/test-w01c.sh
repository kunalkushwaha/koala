#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w01c/evidence/$STAMP"
BUILD="$ROOT/.artifacts/w01b/build"
STAGING="$ROOT/.artifacts/w01c/r/${TOKEN:0:8}"
BIN="$STAGING/koala-guest-execution-fixture"
WRAPPER="$STAGING/koala-exec-status"
CONTAINER="koala-w01c-extract-${TOKEN:0:8}"

mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w01b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w01b/swiftpm-module-cache"

cleanup() { docker rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM

test -f "$F02/vmlinux.container"
test -f "$F02/init.ext4"
test -f "$F02/base.ext4"
test -f "$F02/writable.ext4"
"$SCRIPT_DIR/prepare-f08.sh" 2>&1 | tee "$EVIDENCE/prepare-f08.txt"

python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w01c-guest-builder "$ROOT/Experiments/F08/Guest" \
  2>&1 | tee "$EVIDENCE/guest-helper-build.txt"
docker create --name "$CONTAINER" koala-w01c-guest-builder >/dev/null
docker cp "$CONTAINER:/koala-exec-status" "$WRAPPER"
cleanup
file "$WRAPPER" | tee "$EVIDENCE/guest-wrapper-file.txt"
shasum -a 256 "$WRAPPER" >"$EVIDENCE/guest-wrapper-sha256.txt"

swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaWorkerTests --no-parallel 2>&1 | tee "$EVIDENCE/worker-tests.txt"
swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaExecutionTests --no-parallel 2>&1 | tee "$EVIDENCE/execution-tests.txt"
swift build --disable-sandbox --scratch-path "$BUILD" -c release \
  --product koala-guest-execution-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
cp "$BUILD/arm64-apple-macosx/release/koala-guest-execution-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.guest-execution-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN" \
  2>"$EVIDENCE/codesign-verify.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" \
  2>"$EVIDENCE/codesign-display.txt"

"$BIN" suite "$EVIDENCE/hardware" "$F02" "$F08" "$WRAPPER" \
  2>&1 | tee "$EVIDENCE/hardware.stdout"
python3 "$SCRIPT_DIR/validate_w01c.py" "$EVIDENCE" | \
  tee "$EVIDENCE/validator.stdout"

KOALA_TEST_SERIAL=1 "$SCRIPT_DIR/test-c07.sh" \
  >"$EVIDENCE/c07-regression.txt" 2>&1
"$SCRIPT_DIR/test-c09c.sh" >"$EVIDENCE/c09c-regression.txt" 2>&1
"$SCRIPT_DIR/test-w01a.sh" >"$EVIDENCE/w01a-regression.txt" 2>&1
"$SCRIPT_DIR/test-w01b.sh" >"$EVIDENCE/w01b-regression.txt" 2>&1
swift test --disable-sandbox --scratch-path "$BUILD" --no-parallel \
  2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --scratch-path "$BUILD" -c release \
  2>&1 | tee "$EVIDENCE/full-release-build.txt"

bash -n "$SCRIPT_DIR/test-w01c.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w01c/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w01c.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
