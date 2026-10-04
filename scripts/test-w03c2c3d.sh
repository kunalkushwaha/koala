#!/bin/bash
# W03C2C3D: a job deadline expires during an actual host sleep.
# The harness puts the Mac to sleep with `pmset sleepnow`; the operator wakes
# it manually after at least one minute, or a dark wake completes the case.
set -euo pipefail
umask 077

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SHORT="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c3d/evidence/$STAMP"
BUILD="${KOALA_W03C2C3D_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w03c2c3d/r/$SHORT"
BIN="$STAGING/koala-job-volume-success-fixture"
C3B_TOOLS="${KOALA_W03C2C3B_RUNTIME_TOOLS:-$ROOT/.artifacts/w03c2c3b/r/75d14ba7}"
CASE_ROOT="$EVIDENCE/case"
CONTROL="$EVIDENCE/control"
RUNTIME="/tmp/koala-c3d-$SHORT-runtime"
FIXTURE_PID=""

mkdir -p "$EVIDENCE" "$EVIDENCE/bin" "$STAGING" "$CONTROL" "$RUNTIME"
chmod 700 "$EVIDENCE" "$EVIDENCE/bin" "$STAGING" "$CONTROL" "$RUNTIME"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c3d/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c3d/swiftpm-module-cache"

cleanup() {
  if test -n "$FIXTURE_PID" && kill -0 "$FIXTURE_PID" 2>/dev/null; then
    kill "$FIXTURE_PID" 2>/dev/null || true
    wait "$FIXTURE_PID" 2>/dev/null || true
  fi
  # Workers deliberately outlive their manager; end any left by an aborted case.
  pkill -f -- "--run-dir $RUNTIME/" 2>/dev/null || true
  rm -rf "$RUNTIME"
}
trap cleanup EXIT INT TERM

# Waits on wall time so that time spent asleep counts toward the limit.
wait_file() {
  local path="$1" limit="${2:-300}" started
  started="$(date +%s)"
  while ! test -f "$path"; do
    if test "$(( $(date +%s) - started ))" -ge "$limit"; then
      echo "timed out waiting for $path" >&2
      return 1
    fi
    if test -n "$FIXTURE_PID" && ! kill -0 "$FIXTURE_PID" 2>/dev/null; then
      echo "fixture exited before $path" >&2
      return 1
    fi
    sleep 0.05
  done
}

snapshot() {
  local database="$1" prefix="$2"
  sqlite3 -json "$database" \
    "select id,kind,state,checkpoint,error_code,created_at from operations order by created_at,id" \
    >"$prefix-operations.json"
  sqlite3 -json "$database" \
    "select id,vm_id,run_id,state,reason,exit_code,signal from executions order by id" \
    >"$prefix-executions.json"
  sqlite3 -json "$database" \
    "select execution_id,operation_id,reason,checkpoint,requested_at,completed_at from execution_enforcements order by execution_id" \
    >"$prefix-enforcements.json"
  sqlite3 -json "$database" \
    "select v.id,v.observed_state,c.state cleanup_state,c.checkpoint from vms v left join cleanup_intents c on c.vm_id=v.id order by v.id" \
    >"$prefix-vms.json"
  sqlite3 -json "$database" \
    "select id,vm_id,owner_pid,owner_start_identity,started_at,termination_confirmed_at from runs order by id" \
    >"$prefix-runs.json"
}

test -f "$F02/vmlinux.container"
test -x "$C3B_TOOLS/busybox"
test -x "$C3B_TOOLS/koala-exec-status"
cp "$C3B_TOOLS/busybox" "$STAGING/busybox"
cp "$C3B_TOOLS/koala-exec-status" "$STAGING/koala-exec-status"
chmod 700 "$STAGING/busybox" "$STAGING/koala-exec-status"

for filter in HostPowerObserverTests WakeRecoveryCoordinatorTests KoalaJobsTests KoalaStorageTests \
  KoalaExecutionTests KoalaManagerTests KoalaRuntimeTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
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

pmset -g >"$EVIDENCE/pmset-settings.txt"
"$BIN" sleep-deadline "$CASE_ROOT" "$CONTROL" "$F02" "$F08" \
  "$STAGING/busybox" "$STAGING/koala-exec-status" "$BIN" "$RUNTIME" \
  >"$CONTROL/fixture.stdout" 2>"$CONTROL/fixture.stderr" &
FIXTURE_PID=$!
wait_file "$CONTROL/sleep-ready.json" 600
READY_DB="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["stateDatabasePath"])' "$CONTROL/sleep-ready.json")"
READY_RUNTIME="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runtimeDirectory"])' "$CONTROL/sleep-ready.json")"
snapshot "$READY_DB" "$CONTROL/pre-sleep"
cp "$READY_RUNTIME/process.json" "$EVIDENCE/process-pre-sleep.json"
ps -axo pid,ppid,pgid,state,command >"$EVIDENCE/processes-pre-sleep.txt"
pmset -g assertions >"$EVIDENCE/pmset-assertions-pre-sleep.txt"
date -u +%Y-%m-%dT%H:%M:%SZ >"$EVIDENCE/sleep-requested-at.txt"

echo "W03C2C3D: requesting host sleep now. Wake the Mac after at least 1 minute." >&2
set +e
pmset sleepnow >"$EVIDENCE/pmset-sleepnow.txt" 2>&1
SLEEP_STATUS=$?
set -e
printf '%s\n' "$SLEEP_STATUS" >"$EVIDENCE/pmset-sleepnow-status.txt"
if test "$SLEEP_STATUS" -ne 0; then
  echo "W03C2C3D: pmset sleepnow failed; put the Mac to sleep manually now." >&2
fi
wait_file "$CONTROL/wake-observed.json" 14400
date -u +%Y-%m-%dT%H:%M:%SZ >"$EVIDENCE/wake-observed-at.txt"
snapshot "$READY_DB" "$CONTROL/post-wake"

set +e
wait "$FIXTURE_PID"
FIXTURE_STATUS=$?
set -e
FIXTURE_PID=""
printf '%s\n' "$FIXTURE_STATUS" >"$EVIDENCE/fixture-status.txt"
test "$FIXTURE_STATUS" -eq 0
test -f "$CONTROL/sleep-final.json"
snapshot "$READY_DB" "$CONTROL/final"
sqlite3 "$READY_DB" ".backup '$EVIDENCE/final-state.sqlite3'"
pmset -g log | grep -E "^[0-9-]+ [0-9:]+ [+-][0-9]+ (Sleep|Wake|DarkWake) " | tail -2000 \
  >"$EVIDENCE/pmset-sleep-wake-log.txt" || true

mkdir -p "$EVIDENCE/runtime"
for directory in "$RUNTIME"/*/; do
  run="$(basename "$directory")"
  mkdir -p "$EVIDENCE/runtime/$run"
  for name in events.jsonl serial.log plan.json bootstrap.json; do
    if test -f "$directory/$name"; then cp "$directory/$name" "$EVIDENCE/runtime/$run/$name"; fi
  done
done
WRITABLE_PATH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["writableVolumePath"])' "$CONTROL/sleep-ready.json")"
"$BIN" inspect-volume "$WRITABLE_PATH" >"$EVIDENCE/writable-inspection.json"
ps -axo pid,ppid,pgid,state,command >"$EVIDENCE/processes-final.txt"

python3 "$SCRIPT_DIR/validate_w03c2c3d.py" "$EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/validator.stdout"

C3C_EVIDENCE="${KOALA_W03C2C3C_EVIDENCE:-$ROOT/.artifacts/w03c2c3c/evidence/20261003T234545Z-c21680f3-024e-48c1-9ec9-09df68811be0}"
C3B_EVIDENCE="${KOALA_W03C2C3B_EVIDENCE:-$ROOT/.artifacts/w03c2c3b/evidence/20261003T210619Z-75d14ba7-2dc0-4873-a41b-269abd4726e8}"
python3 "$SCRIPT_DIR/validate_w03c2c3c.py" "$C3C_EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/c3c-validator.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c3b.py" "$C3B_EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/c3b-validator.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c3a.py" "$C3B_EVIDENCE/c3a-regression" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/c3a-validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w03c2c3d.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c3d/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c3d.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
