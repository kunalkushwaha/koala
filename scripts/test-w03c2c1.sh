#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c1/evidence/$STAMP"
BUILD="${KOALA_W03C2C1_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w03c2c1/r/${TOKEN:0:8}"
BIN="$STAGING/koala-job-root-fixture"
HELPER="$STAGING/koala-exec-status"
BUSYBOX="$STAGING/busybox"
CONTAINER="koala-w03c2c1-extract-${TOKEN:0:8}"
LIVE_RUNTIME="/tmp/koala-c1-${TOKEN:0:8}"

mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c1/swiftpm-module-cache"

cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$LIVE_RUNTIME"
}
trap cleanup EXIT INT TERM

test -f "$F02/vmlinux.container"
test -f "$F02/init.ext4"
test -f "$F02/base.ext4"

python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w03c2c1-guest-builder "$ROOT/Experiments/F08/Guest" \
  2>&1 | tee "$EVIDENCE/guest-helper-build.txt"
docker create --name "$CONTAINER" koala-w03c2c1-guest-builder >/dev/null
docker cp "$CONTAINER:/koala-exec-status" "$HELPER"
docker cp "$CONTAINER:/bin/busybox" "$BUSYBOX"
cleanup
file "$HELPER" | tee "$EVIDENCE/guest-helper-file.txt"
shasum -a 256 "$HELPER" >"$EVIDENCE/guest-helper-sha256.txt"
file "$BUSYBOX" | tee "$EVIDENCE/busybox-file.txt"
shasum -a 256 "$BUSYBOX" >"$EVIDENCE/busybox-sha256.txt"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter RuntimeResolverTests --no-parallel 2>&1 | tee "$EVIDENCE/RuntimeResolverTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaWorkerTests --no-parallel 2>&1 | tee "$EVIDENCE/KoalaWorkerTests.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-root-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
cp "$BUILD/arm64-apple-macosx/release/koala-job-root-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.job-root-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN" \
  2>"$EVIDENCE/codesign-verify.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" \
  2>"$EVIDENCE/codesign-display.txt"

"$BIN" suite "$EVIDENCE/hardware" "$F02" "$BUSYBOX" "$HELPER" "$BIN" \
  "$LIVE_RUNTIME" \
  2>&1 | tee "$EVIDENCE/hardware.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/validate_w03c2c1.py" "$EVIDENCE" | \
  tee "$EVIDENCE/validator.stdout"

"$SCRIPT_DIR/test-c04.sh" >"$EVIDENCE/c04-regression.txt" 2>&1
"$SCRIPT_DIR/test-c05.sh" >"$EVIDENCE/c05-regression.txt" 2>&1
KOALA_TEST_SERIAL=1 "$SCRIPT_DIR/test-c07.sh" >"$EVIDENCE/c07-regression.txt" 2>&1
"$SCRIPT_DIR/test-c09c.sh" >"$EVIDENCE/c09c-regression.txt" 2>&1
"$SCRIPT_DIR/test-c10c.sh" >"$EVIDENCE/c10c-regression.txt" 2>&1
"$SCRIPT_DIR/test-w01c.sh" >"$EVIDENCE/w01c-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03b.sh" >"$EVIDENCE/w03b-regression.txt" 2>&1
"$SCRIPT_DIR/test-w03c2b.sh" >"$EVIDENCE/w03c2b-regression.txt" 2>&1

swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | \
  tee "$EVIDENCE/contract-check.txt"

bash -n "$SCRIPT_DIR/test-w03c2c1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c1/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
