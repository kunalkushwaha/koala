#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c08/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c08/build"
WORK="$EVIDENCE/work"
BIN="$EVIDENCE/bin"
MOUNT=""
SLEEP_PID=""
mkdir -p "$WORK" "$BIN"
chmod 700 "$EVIDENCE" "$WORK"

cleanup() {
  if [[ -n "$SLEEP_PID" ]]; then
    kill "$SLEEP_PID" >/dev/null 2>&1 || true
    wait "$SLEEP_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "$MOUNT" && -d "$MOUNT" ]]; then
    hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c08/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c08/swiftpm-module-cache"

cmp "$ROOT/docs/contracts/state.sql" \
  "$ROOT/Sources/KoalaCore/Resources/state-v1.sql"
swift test --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-resources-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
cp "$BUILD/arm64-apple-macosx/debug/koala-resources-fixture" \
  "$BIN/koala-resources-fixture"

"$BIN/koala-resources-fixture" suite "$WORK/suite" \
  >"$EVIDENCE/suite-report.json" 2>"$EVIDENCE/suite.stderr"
sysctl -n hw.memsize >"$EVIDENCE/sysctl-hw-memsize.txt"
vm_stat >"$EVIDENCE/vm-stat.txt"
df -k "$WORK/suite" >"$EVIDENCE/df-suite.txt"

/bin/sleep 30 &
SLEEP_PID=$!
"$BIN/koala-resources-fixture" process "$SLEEP_PID" \
  >"$EVIDENCE/process-report.json"
ps -o rss= -p "$SLEEP_PID" | tr -d ' ' >"$EVIDENCE/process-rss-kib.txt"
kill "$SLEEP_PID"
wait "$SLEEP_PID" >/dev/null 2>&1 || true
SLEEP_PID=""

PRESSURE="$WORK/pressure"
mkdir -p "$PRESSURE/state" "$PRESSURE/mount"
IMAGE="$PRESSURE/c08-pressure.sparseimage"
MOUNT="$PRESSURE/mount"
hdiutil create -quiet -size 256m -fs APFS -volname KOALA_C08_PRESSURE \
  -type SPARSE -ov "$IMAGE"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" "$IMAGE"
"$BIN/koala-resources-fixture" pressure-setup "$PRESSURE/state" "$MOUNT" \
  >"$EVIDENCE/pressure-before.json"
shasum -a 256 "$MOUNT/persistent.data" \
  >"$EVIDENCE/pressure-sentinel-before.sha256"
set +e
dd if=/dev/zero of="$MOUNT/filler" bs=1m status=none \
  2>"$EVIDENCE/pressure-dd.stderr"
DD_STATUS=$?
set -e
printf '%s\n' "$DD_STATUS" >"$EVIDENCE/pressure-dd-status.txt"
sync
df -k "$MOUNT" >"$EVIDENCE/df-pressure.txt"
"$BIN/koala-resources-fixture" pressure-check "$PRESSURE/state" "$MOUNT" \
  >"$EVIDENCE/pressure-after.json"
shasum -a 256 "$MOUNT/persistent.data" \
  >"$EVIDENCE/pressure-sentinel-after.sha256"
hdiutil detach "$MOUNT" -force >/dev/null
MOUNT=""

python3 "$SCRIPT_DIR/validate_c08.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
shasum -a 256 "$BIN/koala-resources-fixture" >"$EVIDENCE/fixture-sha256.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sparseimage' -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
