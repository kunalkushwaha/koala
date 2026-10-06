#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c3a/evidence/$STAMP"
BUILD="${KOALA_W03C2C3A_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w03c2c3a/r/${TOKEN:0:8}"
BIN="$STAGING/koala-job-volume-success-fixture"
HELPER="$STAGING/koala-exec-status"
BUSYBOX="$STAGING/busybox"
CONTAINER="koala-w03c2c3a-extract-${TOKEN:0:8}"
LIVE_RUNTIME="/tmp/koala-c3a-${TOKEN:0:8}"

mkdir -p "$EVIDENCE/bin" "$STAGING"
chmod 700 "$EVIDENCE" "$EVIDENCE/bin" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c3a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c3a/swiftpm-module-cache"

cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$LIVE_RUNTIME"
}
trap cleanup EXIT INT TERM

test -f "$F02/vmlinux.container"
test -f "$F02/init.ext4"
test -f "$F02/base.ext4"
test -f "$F02/writable.ext4"
test -f "$F08/vmlinux.container"
test -f "$F08/root-8192.ext4"
test -f "$F08/package-lock.txt"

python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w03c2c3a-guest-builder "$ROOT/Experiments/F08/Guest" \
  2>&1 | tee "$EVIDENCE/guest-helper-build.txt"
docker create --name "$CONTAINER" koala-w03c2c3a-guest-builder >/dev/null
docker cp "$CONTAINER:/koala-exec-status" "$HELPER"
docker cp "$CONTAINER:/bin/busybox" "$BUSYBOX"
docker rm -f "$CONTAINER" >/dev/null
file "$HELPER" | tee "$EVIDENCE/guest-helper-file.txt"
shasum -a 256 "$HELPER" >"$EVIDENCE/guest-helper-sha256.txt"
file "$BUSYBOX" | tee "$EVIDENCE/busybox-file.txt"
shasum -a 256 "$BUSYBOX" >"$EVIDENCE/busybox-sha256.txt"

for suite in KoalaManagerTests KoalaExecutionTests KoalaJobsTests \
  KoalaLifecycleStateTests KoalaRuntimeTests KoalaStorageTests KoalaWorkerTests
do
  swift test --disable-sandbox --disable-automatic-resolution \
    --scratch-path "$BUILD" --filter "$suite" --no-parallel \
    2>&1 | tee "$EVIDENCE/$suite.txt"
done

swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-volume-success-fixture \
  2>&1 | tee "$EVIDENCE/release-build.txt"
cp "$BUILD/arm64-apple-macosx/release/koala-job-volume-success-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN" \
  2>"$EVIDENCE/codesign-verify.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" \
  2>"$EVIDENCE/codesign-display.txt"
cp "$BIN" "$EVIDENCE/bin/koala-job-volume-success-fixture"

"$BIN" disruption "$EVIDENCE/hardware" "$F02" "$F08" "$BUSYBOX" "$HELPER" \
  "$BIN" "$LIVE_RUNTIME" 2>&1 | tee "$EVIDENCE/hardware.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c3a.py" "$EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/validator.stdout"

mkdir -p "$EVIDENCE/b2b-regression"
chmod 700 "$EVIDENCE/b2b-regression"
"$BIN" matrix "$EVIDENCE/b2b-regression/hardware" "$F02" "$F08" \
  "$BUSYBOX" "$HELPER" "$BIN" "$LIVE_RUNTIME" \
  2>&1 | tee "$EVIDENCE/b2b-regression/hardware.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c2b2b.py" "$EVIDENCE/b2b-regression" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | \
  tee "$EVIDENCE/b2b-regression/validator.stdout"

mkdir -p "$EVIDENCE/b2a-regression"
chmod 700 "$EVIDENCE/b2a-regression"
"$BIN" suite "$EVIDENCE/b2a-regression/hardware" "$F02" "$F08" \
  "$BUSYBOX" "$HELPER" "$BIN" "$LIVE_RUNTIME" \
  2>&1 | tee "$EVIDENCE/b2a-regression/hardware.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c2b2a.py" "$EVIDENCE/b2a-regression" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | \
  tee "$EVIDENCE/b2a-regression/validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | \
  tee "$EVIDENCE/contract-check.txt"

bash -n "$SCRIPT_DIR/test-w03c2c3a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c3a/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c3a.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
