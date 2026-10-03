#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c05/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c05/build"
WORK="$EVIDENCE/work"
CAPACITY=$((128 * 1024 * 1024))
mkdir -p "$EVIDENCE" "$WORK"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c05/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c05/swiftpm-module-cache"

MOUNT=""
PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if [[ -n "$MOUNT" && -d "$MOUNT" ]]; then
    hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-storage-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
BIN="$BUILD/arm64-apple-macosx/debug/koala-storage-fixture"

new_uuid() { uuidgen | tr '[:upper:]' '[:lower:]'; }

expect_status() {
  local expected="$1"; shift
  set +e
  "$@"
  local actual=$?
  set -e
  if [[ "$actual" != "$expected" ]]; then
    echo "C05: expected exit $expected, observed $actual: $*" >&2
    exit 1
  fi
}

for checkpoint in disk-intent-recorded disk-staged disk-published; do
  CASE="$WORK/create-$checkpoint"
  mkdir -p "$CASE"
  DISK="$(new_uuid)"; OP="$(new_uuid)"
  expect_status 86 "$BIN" create "$CASE/state" "$CASE/storage" "$DISK" \
    "crash-${checkpoint#disk-}" "$CAPACITY" "$OP" "crash:$checkpoint" \
    >"$EVIDENCE/create-$checkpoint-crash.json" \
    2>"$EVIDENCE/create-$checkpoint-crash.stderr"
  "$BIN" recover "$CASE/state" "$CASE/storage" \
    >"$EVIDENCE/create-$checkpoint-recovered.json"
done

for checkpoint in disk-delete-intent-recorded disk-trashed; do
  CASE="$WORK/delete-$checkpoint"
  mkdir -p "$CASE"
  DISK="$(new_uuid)"; CREATE_OP="$(new_uuid)"; DELETE_OP="$(new_uuid)"
  "$BIN" create "$CASE/state" "$CASE/storage" "$DISK" \
    "delete-${checkpoint#disk-}" "$CAPACITY" "$CREATE_OP" none \
    >"$EVIDENCE/delete-$checkpoint-created.json"
  expect_status 86 "$BIN" delete "$CASE/state" "$CASE/storage" "$DISK" \
    "$DELETE_OP" "crash:$checkpoint" \
    >"$EVIDENCE/delete-$checkpoint-crash.json" \
    2>"$EVIDENCE/delete-$checkpoint-crash.stderr"
  "$BIN" recover "$CASE/state" "$CASE/storage" \
    >"$EVIDENCE/delete-$checkpoint-recovered.json"
done

for fault in clone uuid-update publish; do
  CASE="$WORK/fault-$fault"
  mkdir -p "$CASE"
  DISK="$(new_uuid)"; OP="$(new_uuid)"
  expect_status 70 "$BIN" create "$CASE/state" "$CASE/storage" "$DISK" \
    "fault-${fault//-}" "$CAPACITY" "$OP" "fault:$fault" \
    >"$EVIDENCE/fault-$fault.json" 2>"$EVIDENCE/fault-$fault.stderr"
  "$BIN" recover "$CASE/state" "$CASE/storage" \
    >"$EVIDENCE/fault-$fault-recovered.json"
done

CASE="$WORK/fault-unlink"
mkdir -p "$CASE"
DISK="$(new_uuid)"; CREATE_OP="$(new_uuid)"; DELETE_OP="$(new_uuid)"
"$BIN" create "$CASE/state" "$CASE/storage" "$DISK" faultunlink \
  "$CAPACITY" "$CREATE_OP" none >"$EVIDENCE/fault-unlink-created.json"
expect_status 70 "$BIN" delete "$CASE/state" "$CASE/storage" "$DISK" \
  "$DELETE_OP" fault:unlink >"$EVIDENCE/fault-unlink.json" \
  2>"$EVIDENCE/fault-unlink.stderr"
"$BIN" recover "$CASE/state" "$CASE/storage" \
  >"$EVIDENCE/fault-unlink-recovered.json"

SCENARIO="$WORK/scenario"
mkdir -p "$SCENARIO/aliases"
VOLUME="$(new_uuid)"; VM="$(new_uuid)"; WRITABLE="$(new_uuid)"
"$BIN" create "$SCENARIO/state" "$SCENARIO/storage" "$VOLUME" persistent \
  "$CAPACITY" "$(new_uuid)" none >"$EVIDENCE/scenario-volume.json"
VOLUME_FILE="$SCENARIO/storage/volumes/$VOLUME/data.ext4"
shasum -a 256 "$VOLUME_FILE" >"$EVIDENCE/scenario-volume-before.sha256"
"$BIN" lease-test "$SCENARIO/state" "$SCENARIO/storage" "$VOLUME" \
  "$SCENARIO/aliases" >"$EVIDENCE/scenario-lease.json"
LOCK_READY="$SCENARIO/lock.ready"
"$BIN" hold-lock "$SCENARIO/storage" "$VOLUME" "$LOCK_READY" \
  >"$EVIDENCE/scenario-lock-holder.stdout" 2>"$EVIDENCE/scenario-lock-holder.stderr" &
LOCK_PID=$!; PIDS+=("$LOCK_PID")
for _ in $(seq 1 100); do [[ -f "$LOCK_READY" ]] && break; sleep 0.02; done
[[ -f "$LOCK_READY" ]]
expect_status 73 "$BIN" delete "$SCENARIO/state" "$SCENARIO/storage" "$VOLUME" \
  "$(new_uuid)" none >"$EVIDENCE/scenario-delete-file-locked.json" \
  2>"$EVIDENCE/scenario-delete-file-locked.stderr"
kill "$LOCK_PID"; wait "$LOCK_PID" 2>/dev/null || true
PIDS=()
"$BIN" seed-vm "$SCENARIO/state" "$VM" "$(new_uuid)" \
  >"$EVIDENCE/scenario-vm.json"
"$BIN" attach "$SCENARIO/state" "$SCENARIO/storage" "$VOLUME" "$VM" /data \
  >"$EVIDENCE/scenario-attached.json"
expect_status 70 "$BIN" delete "$SCENARIO/state" "$SCENARIO/storage" "$VOLUME" \
  "$(new_uuid)" none >"$EVIDENCE/scenario-delete-attached.json" \
  2>"$EVIDENCE/scenario-delete-attached.stderr"
"$BIN" inspect "$SCENARIO/state" "$SCENARIO/storage" \
  >"$EVIDENCE/scenario-after-restart.json"
"$BIN" detach "$SCENARIO/state" "$SCENARIO/storage" "$VOLUME" "$VM" \
  >"$EVIDENCE/scenario-detached.json"
"$BIN" create-writable "$SCENARIO/state" "$SCENARIO/storage" "$WRITABLE" "$VM" \
  "$(new_uuid)" none >"$EVIDENCE/scenario-writable.json"
"$BIN" delete-writable "$SCENARIO/state" "$SCENARIO/storage" "$WRITABLE" \
  "$(new_uuid)" none >"$EVIDENCE/scenario-writable-deleted.json"
"$BIN" inspect "$SCENARIO/state" "$SCENARIO/storage" \
  >"$EVIDENCE/scenario-final.json"
shasum -a 256 "$VOLUME_FILE" >"$EVIDENCE/scenario-volume-after.sha256"
printf '%s\n' "$VOLUME" >"$EVIDENCE/scenario-volume-id.txt"
printf '%s\n' "$WRITABLE" >"$EVIDENCE/scenario-writable-id.txt"

# Real ENOSPC on a disposable APFS image. State remains outside the image so
# freeing the filler allows the same durable preparation intent to recover.
PRESSURE="$WORK/pressure"
mkdir -p "$PRESSURE"
IMAGE="$PRESSURE/enospc.sparseimage"
MOUNT="$PRESSURE/mount"
mkdir -p "$MOUNT"
hdiutil create -quiet -size 256m -fs APFS -volname KOALA_C05_ENOSPC \
  -type SPARSE -ov "$IMAGE"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" "$IMAGE"
printf 'persistent-data-must-survive\n' >"$MOUNT/sentinel"
SENTINEL_BEFORE="$(shasum -a 256 "$MOUNT/sentinel" | awk '{print $1}')"
PREWARM="$(new_uuid)"
"$BIN" create "$PRESSURE/state" "$MOUNT/storage" "$PREWARM" prewarm \
  "$CAPACITY" "$(new_uuid)" none >"$EVIDENCE/enospc-prewarm.json"
"$BIN" delete "$PRESSURE/state" "$MOUNT/storage" "$PREWARM" \
  "$(new_uuid)" none >"$EVIDENCE/enospc-prewarm-delete.json"
dd if=/dev/zero of="$MOUNT/filler" bs=1m status=none || true
sync
PRESSURE_DISK="$(new_uuid)"; PRESSURE_OP="$(new_uuid)"
expect_status 75 "$BIN" create "$PRESSURE/state" "$MOUNT/storage" "$PRESSURE_DISK" \
  pressured "$CAPACITY" "$PRESSURE_OP" none >"$EVIDENCE/enospc-failure.json" \
  2>"$EVIDENCE/enospc-failure.stderr"
rm -f "$MOUNT/filler"
"$BIN" recover "$PRESSURE/state" "$MOUNT/storage" >"$EVIDENCE/enospc-recovered.json"
SENTINEL_AFTER="$(shasum -a 256 "$MOUNT/sentinel" | awk '{print $1}')"
printf '%s\n' "$SENTINEL_BEFORE" >"$EVIDENCE/enospc-sentinel-before.sha256"
printf '%s\n' "$SENTINEL_AFTER" >"$EVIDENCE/enospc-sentinel-after.sha256"
hdiutil detach "$MOUNT" -force >/dev/null
MOUNT=""

python3 "$SCRIPT_DIR/validate_c05.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
