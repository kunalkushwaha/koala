#!/bin/bash
set -euo pipefail
umask 077

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SHORT="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c3c/evidence/$STAMP"
BUILD="${KOALA_W03C2C3C_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w03c2c3c/r/$SHORT"
BIN="$STAGING/koala-job-volume-success-fixture"
C3B_TOOLS="${KOALA_W03C2C3B_RUNTIME_TOOLS:-$ROOT/.artifacts/w03c2c3b/r/75d14ba7}"
HELPER="$STAGING/koala-exec-status"
BUSYBOX="$STAGING/busybox"
IMAGE="$EVIDENCE/apfs-pressure.sparseimage"
MOUNT="$EVIDENCE/mount"
CONTROL="$EVIDENCE/control"
CASE_ROOT="$MOUNT/case"
INPUT_F02="$MOUNT/inputs/f02"
INPUT_F08="$MOUNT/inputs/f08"
INPUT_TOOLS="$MOUNT/inputs/tools"
RUNTIME="/tmp/koala-c3c-$SHORT-runtime"
FIXTURE_PID=""
ATTACHED=0

mkdir -p "$EVIDENCE" "$EVIDENCE/bin" "$STAGING" "$MOUNT" "$CONTROL" "$RUNTIME"
chmod 700 "$EVIDENCE" "$EVIDENCE/bin" "$STAGING" "$MOUNT" "$CONTROL" "$RUNTIME"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c3c/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c3c/swiftpm-module-cache"

cleanup() {
  if test -n "$FIXTURE_PID" && kill -0 "$FIXTURE_PID" 2>/dev/null; then
    kill "$FIXTURE_PID" 2>/dev/null || true
    wait "$FIXTURE_PID" 2>/dev/null || true
  fi
  if test "$ATTACHED" -eq 1; then
    hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$RUNTIME"
}
trap cleanup EXIT INT TERM

wait_file() {
  local path="$1" count=0
  while test "$count" -lt 4800; do
    test -f "$path" && return 0
    count=$((count + 1)); sleep 0.025
  done
  echo "timed out waiting for $path" >&2
  return 1
}

snapshot() {
  local database="$1" prefix="$2"
  sqlite3 -json "$database" \
    "select id,kind,state,checkpoint,error_code from operations order by created_at,id" \
    >"$prefix-operations.json"
  sqlite3 -json "$database" \
    "select id,vm_id,run_id,state,reason,exit_code,signal from executions order by id" \
    >"$prefix-executions.json"
  sqlite3 -json "$database" \
    "select v.id,v.observed_state,c.state cleanup_state,c.checkpoint,c.attempt_count,c.last_error from vms v left join cleanup_intents c on c.vm_id=v.id order by v.id" \
    >"$prefix-vms.json"
  sqlite3 -json "$database" \
    "select id,owner_instance_id,owner_pid,owner_start_identity,termination_confirmed_at from runs order by id" \
    >"$prefix-runs.json"
}

test -f "$F02/vmlinux.container"
test -f "$F08/vmlinux.container"
test -x "$C3B_TOOLS/busybox"
test -x "$C3B_TOOLS/koala-exec-status"
cp "$C3B_TOOLS/busybox" "$BUSYBOX"
cp "$C3B_TOOLS/koala-exec-status" "$HELPER"
chmod 700 "$BUSYBOX" "$HELPER"

for suite in KoalaResourcesTests KoalaManagerTests KoalaJobsTests KoalaRuntimeTests KoalaStorageTests KoalaWorkerTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$suite" --no-parallel 2>&1 | tee "$EVIDENCE/$suite.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-volume-success-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
cp "$BUILD/arm64-apple-macosx/release/koala-job-volume-success-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN" 2>"$EVIDENCE/codesign-verify.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" \
  2>"$EVIDENCE/codesign-display.txt"
cp "$BIN" "$EVIDENCE/bin/koala-job-volume-success-fixture"

hdiutil create -size 4096m -type SPARSE -fs APFS -volname "koala-c3c-$SHORT" \
  "$IMAGE" >"$EVIDENCE/hdiutil-create.txt"
hdiutil attach -nobrowse -owners on -mountpoint "$MOUNT" "$IMAGE" \
  >"$EVIDENCE/hdiutil-attach.txt"
ATTACHED=1
hdiutil info >"$EVIDENCE/hdiutil-info-attached.txt"
printf 'koala-pressure-sentinel-%s\n' "$TOKEN" >"$MOUNT/sentinel"
chmod 600 "$MOUNT/sentinel"
shasum -a 256 "$MOUNT/sentinel" >"$EVIDENCE/sentinel-before.sha256"
df -k "$MOUNT" >"$EVIDENCE/df-attached.txt"
mkdir -p "$INPUT_F02" "$INPUT_F08" "$INPUT_TOOLS"
chmod 700 "$MOUNT/inputs" "$INPUT_F02" "$INPUT_F08" "$INPUT_TOOLS"
for name in vmlinux.container init.ext4 base.ext4 writable.ext4; do
  rsync -S "$F02/$name" "$INPUT_F02/$name"
  chmod 600 "$INPUT_F02/$name"
done
for name in vmlinux.container root-8192.ext4 package-lock.txt; do
  rsync -S "$F08/$name" "$INPUT_F08/$name"
  chmod 600 "$INPUT_F08/$name"
done
cp "$BUSYBOX" "$INPUT_TOOLS/busybox"
cp "$HELPER" "$INPUT_TOOLS/koala-exec-status"
chmod 700 "$INPUT_TOOLS/busybox" "$INPUT_TOOLS/koala-exec-status"
du -k "$MOUNT/inputs" >"$EVIDENCE/staged-inputs-du.txt"
find "$MOUNT/inputs" -type f -exec stat -f '%N %z %b' {} \; | sort \
  >"$EVIDENCE/staged-inputs-stat.txt"
df -k "$MOUNT" >"$EVIDENCE/df-staged.txt"

"$BIN" pressure "$CASE_ROOT" "$CONTROL" "$INPUT_F02" "$INPUT_F08" \
  "$INPUT_TOOLS/busybox" "$INPUT_TOOLS/koala-exec-status" \
  "$BIN" "$RUNTIME" >"$CONTROL/fixture.stdout" 2>"$CONTROL/fixture.stderr" &
FIXTURE_PID=$!
wait_file "$CONTROL/pressure-ready.json"
cp "$CONTROL/pressure-ready.json" "$EVIDENCE/pressure-ready-copy.json"
READY_DB="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["stateDatabasePath"])' "$CONTROL/pressure-ready.json")"
READY_RUNTIME="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runtimeDirectory"])' "$CONTROL/pressure-ready.json")"
snapshot "$READY_DB" "$CONTROL/pre-pressure"
cp "$READY_RUNTIME/process.json" "$EVIDENCE/process-pressure.json"
ps -axo pid,ppid,pgid,state,command >"$EVIDENCE/processes-pressure.txt"
df -k "$MOUNT" >"$EVIDENCE/df-ready.txt"
MOUNT_DEVICE="$(df -k "$MOUNT" | awk 'END {print $1}')"
python3 - "$CASE_ROOT" "$CASE_ROOT/storage" "$MOUNT_DEVICE" >"$EVIDENCE/filesystem.json" <<'PY'
import json, os, sys
print(json.dumps({
    "outputDevice": os.stat(sys.argv[1]).st_dev,
    "storageDevice": os.stat(sys.argv[2]).st_dev,
    "mountDevice": sys.argv[3],
}, sort_keys=True))
PY

AVAILABLE_KIB="$(df -k "$MOUNT" | awk 'END {print $4}')"
FILL_MIB=$((AVAILABLE_KIB / 1024 - 64))
test "$FILL_MIB" -gt 0
printf '%s\n' "$FILL_MIB" >"$EVIDENCE/initial-filler-mib.txt"
dd if=/dev/zero of="$MOUNT/pressure-filler" bs=1m count="$FILL_MIB" \
  2>"$EVIDENCE/initial-dd.stderr"
sync
df -k "$MOUNT" >"$EVIDENCE/df-pressure.txt"
: >"$CONTROL/pressure-trigger"; chmod 600 "$CONTROL/pressure-trigger"
wait_file "$CONTROL/pressure-report.json"
wait_file "$CONTROL/cleanup-gate-reached"
sqlite3 "$READY_DB" "PRAGMA wal_checkpoint(TRUNCATE);" \
  >"$EVIDENCE/wal-checkpoint.txt"

set +e
dd if=/dev/zero of="$MOUNT/enospc-filler" bs=1m 2>"$EVIDENCE/enospc-dd.stderr"
DD_STATUS=$?
set -e
printf '%s\n' "$DD_STATUS" >"$EVIDENCE/enospc-dd-status.txt"
test "$DD_STATUS" -ne 0
sync
df -k "$MOUNT" >"$EVIDENCE/df-full.txt"
: >"$CONTROL/enospc-ready"; chmod 600 "$CONTROL/enospc-ready"
wait_file "$CONTROL/enospc-boundary.json"
snapshot "$READY_DB" "$CONTROL/enospc"

rm "$MOUNT/pressure-filler" "$MOUNT/enospc-filler"
sync
df -k "$MOUNT" >"$EVIDENCE/df-recovered.txt"
: >"$CONTROL/pressure-released"; chmod 600 "$CONTROL/pressure-released"
set +e
wait "$FIXTURE_PID"
FIXTURE_STATUS=$?
set -e
FIXTURE_PID=""
printf '%s\n' "$FIXTURE_STATUS" >"$EVIDENCE/fixture-status.txt"
test "$FIXTURE_STATUS" -eq 0
wait_file "$CONTROL/pressure-final.json"
snapshot "$READY_DB" "$CONTROL/final"
sqlite3 "$READY_DB" ".backup '$EVIDENCE/final-state.sqlite3'"

mkdir -p "$EVIDENCE/runtime"
cp "$READY_RUNTIME/events.jsonl" "$EVIDENCE/runtime/events.jsonl"
cp "$READY_RUNTIME/serial.log" "$EVIDENCE/runtime/serial.log"
cp "$READY_RUNTIME/plan.json" "$EVIDENCE/runtime/plan.json"
cp "$READY_RUNTIME/bootstrap.json" "$EVIDENCE/runtime/bootstrap.json"
WRITABLE_PATH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["writableVolumePath"])' "$CONTROL/pressure-ready.json")"
READ_ONLY_PATH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["readOnlyVolumePath"])' "$CONTROL/pressure-ready.json")"
"$BIN" inspect-volume "$WRITABLE_PATH" >"$EVIDENCE/writable-inspection.json"
"$BIN" inspect-volume "$READ_ONLY_PATH" >"$EVIDENCE/read-only-inspection.json"
shasum -a 256 "$MOUNT/sentinel" >"$EVIDENCE/sentinel-after.sha256"
find "$MOUNT" -maxdepth 1 -type f -print >"$EVIDENCE/mount-files-after.txt"
ps -axo pid,ppid,pgid,state,command >"$EVIDENCE/processes-final.txt"

hdiutil detach "$MOUNT" >"$EVIDENCE/hdiutil-detach.txt"
ATTACHED=0
printf 'detached\n' >"$EVIDENCE/image-detached.txt"
hdiutil info >"$EVIDENCE/hdiutil-info-detached.txt"
rm "$IMAGE"
printf 'removed after successful detach\n' >"$EVIDENCE/image-removed.txt"

python3 "$SCRIPT_DIR/validate_w03c2c3c.py" "$EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/validator.stdout"

C3B_EVIDENCE="${KOALA_W03C2C3B_EVIDENCE:-$ROOT/.artifacts/w03c2c3b/evidence/20261003T210619Z-75d14ba7-2dc0-4873-a41b-269abd4726e8}"
python3 "$SCRIPT_DIR/validate_w03c2c3b.py" "$C3B_EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/c3b-validator.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c3a.py" "$C3B_EVIDENCE/c3a-regression" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/c3a-validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w03c2c3c.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c3c/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c3c.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
