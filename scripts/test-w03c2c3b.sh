#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SHORT="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c3b/evidence/$STAMP"
BUILD="${KOALA_W03C2C3B_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w03c2c3b/r/$SHORT"
BIN="$STAGING/koala-job-volume-success-fixture"
HELPER="$STAGING/koala-exec-status"
BUSYBOX="$STAGING/busybox"
CONTAINER="koala-w03c2c3b-extract-$SHORT"
UID_VALUE="$(id -u)"
ACTIVE_LABELS=""
C3A_RUNTIME="/tmp/koala-c3b-$SHORT-c3a-regression"

mkdir -p "$EVIDENCE/hardware" "$EVIDENCE/bin" "$STAGING"
chmod 700 "$EVIDENCE" "$EVIDENCE/hardware" "$EVIDENCE/bin" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c3b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c3b/swiftpm-module-cache"

cleanup() {
  for label in $ACTIVE_LABELS; do
    launchctl bootout "gui/$UID_VALUE/$label" >/dev/null 2>&1 || true
  done
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  for boundary in accepted execution-active termination-confirmed; do
    rm -rf "/tmp/koala-c3b-$SHORT-$boundary"
  done
  rm -rf "$C3A_RUNTIME"
}
trap cleanup EXIT INT TERM

wait_file() {
  local path="$1" count=0
  while [ "$count" -lt 800 ]; do
    test -f "$path" && return 0
    count=$((count + 1)); sleep 0.05
  done
  echo "timed out waiting for $path" >&2; return 1
}

wait_report() {
  local path="$1" first_instance="$2" terminal="$3" count=0
  while [ "$count" -lt 1200 ]; do
    if python3 - "$path" "$first_instance" "$terminal" <<'PY' 2>/dev/null
import json, sys
r=json.load(open(sys.argv[1]))
assert r["managerInstanceID"] != sys.argv[2]
assert r["terminal"] is (sys.argv[3] == "true")
PY
    then return 0; fi
    count=$((count + 1)); sleep 0.05
  done
  echo "timed out waiting for replacement report $path" >&2; return 1
}

write_plist() {
  local label="$1" case_root="$2" live_root="$3" plist="$4"
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>$BIN</string><string>replacement-manager</string><string>$case_root</string>
<string>$F02</string><string>$F08</string><string>$BUSYBOX</string>
<string>$HELPER</string><string>$BIN</string><string>$live_root</string>
</array>
<key>RunAtLoad</key><false/><key>KeepAlive</key><false/>
<key>AbandonProcessGroup</key><true/><key>ProcessType</key><string>Interactive</string>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>ExitTimeOut</key><integer>20</integer><key>ThrottleInterval</key><integer>1</integer>
<key>StandardOutPath</key><string>$case_root/manager.stdout</string>
<key>StandardErrorPath</key><string>$case_root/manager.stderr</string>
</dict></plist>
EOF
  chmod 600 "$plist"
  plutil -lint "$plist" >/dev/null
}

snapshot() {
  local database="$1" output="$2"
  sqlite3 -json "$database" "select id,kind,state,checkpoint,error_code from operations order by created_at,id" >"$output-operations.json"
  sqlite3 -json "$database" "select id,vm_id,run_id,state,reason,exit_code,signal from executions order by id" >"$output-executions.json"
  sqlite3 -json "$database" "select v.id,v.observed_state,c.state cleanup_state from vms v left join cleanup_intents c on c.vm_id=v.id order by v.id" >"$output-vms.json"
  sqlite3 -json "$database" "select id,owner_instance_id,owner_pid,owner_start_identity,termination_confirmed_at from runs order by id" >"$output-runs.json"
}

run_case() {
  local boundary="$1" label="dev.koala.c3b.$SHORT.${1//-/.}"
  local case_root="$EVIDENCE/hardware/$boundary"
  local live_root="/tmp/koala-c3b-$SHORT-$boundary"
  "$BIN" replacement-prepare "$case_root" "$boundary" "$F02" "$F08" \
    "$BUSYBOX" "$HELPER" "$BIN" "$live_root" >"$case_root.prepare.json"
  write_plist "$label" "$case_root" "$live_root" "$case_root/manager.plist"
  launchctl bootstrap "gui/$UID_VALUE" "$case_root/manager.plist"
  ACTIVE_LABELS="$ACTIVE_LABELS $label"
  launchctl kickstart -p "gui/$UID_VALUE/$label" >"$case_root/first-kickstart.pid"
  wait_file "$case_root/manager-gate-reached"
  cp "$case_root/manager-report.json" "$case_root/manager-first.json"
  snapshot "$case_root/state/state.sqlite3" "$case_root/pre-kill"
  launchctl print "gui/$UID_VALUE/$label" >"$case_root/launchctl-first.txt"
  ps -axo pid,ppid,pgid,state,command >"$case_root/processes-first.txt"
  local run_id
  run_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["identity"]["runID"])' "$case_root/replacement.json")"
  if test -f "$live_root/$run_id/process.json"; then
    cp "$live_root/$run_id/process.json" "$case_root/worker-first.json"
    cp "$live_root/$run_id/events.jsonl" "$case_root/journal-first.jsonl"
  fi
  local first_instance first_pid
  first_instance="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["managerInstanceID"])' "$case_root/manager-first.json")"
  first_pid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$case_root/manager-first.json")"
  launchctl kill SIGKILL "gui/$UID_VALUE/$label"
  for _ in {1..200}; do ! kill -0 "$first_pid" 2>/dev/null && break; sleep 0.025; done
  ! kill -0 "$first_pid" 2>/dev/null
  : >"$case_root/manager-gate-release"; chmod 600 "$case_root/manager-gate-release"
  launchctl kickstart -p "gui/$UID_VALUE/$label" >"$case_root/replacement-kickstart.pid"
  wait_report "$case_root/manager-report.json" "$first_instance" true
  cp "$case_root/manager-report.json" "$case_root/manager-replacement.json"
  snapshot "$case_root/state/state.sqlite3" "$case_root/final"
  launchctl print "gui/$UID_VALUE/$label" >"$case_root/launchctl-final.txt" || true
  cp "$live_root/$run_id/events.jsonl" "$case_root/journal-final.jsonl"
  cp "$live_root/$run_id/serial.log" "$case_root/serial-final.log"
  cp "$live_root/$run_id/plan.json" "$case_root/plan-final.json"
  cp "$live_root/$run_id/bootstrap.json" "$case_root/bootstrap-final.json"
  launchctl bootout "gui/$UID_VALUE/$label"
  ACTIVE_LABELS="${ACTIVE_LABELS/ $label/}"
}

test -f "$F02/vmlinux.container"; test -f "$F08/vmlinux.container"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w03c2c3b-guest-builder "$ROOT/Experiments/F08/Guest" \
  2>&1 | tee "$EVIDENCE/guest-helper-build.txt"
docker create --name "$CONTAINER" koala-w03c2c3b-guest-builder >/dev/null
docker cp "$CONTAINER:/koala-exec-status" "$HELPER"
docker cp "$CONTAINER:/bin/busybox" "$BUSYBOX"
docker rm -f "$CONTAINER" >/dev/null

for suite in KoalaJobsTests KoalaManagerTests KoalaRuntimeTests KoalaStorageTests KoalaWorkerTests; do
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
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" 2>"$EVIDENCE/codesign-display.txt"
cp "$BIN" "$EVIDENCE/bin/koala-job-volume-success-fixture"

run_case accepted
run_case execution-active
run_case termination-confirmed
python3 "$SCRIPT_DIR/validate_w03c2c3b.py" "$EVIDENCE" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | tee "$EVIDENCE/validator.stdout"

mkdir -p "$EVIDENCE/c3a-regression"
chmod 700 "$EVIDENCE/c3a-regression"
"$BIN" disruption "$EVIDENCE/c3a-regression/hardware" "$F02" "$F08" \
  "$BUSYBOX" "$HELPER" "$BIN" "$C3A_RUNTIME" \
  2>&1 | tee "$EVIDENCE/c3a-regression/hardware.stdout"
python3 "$SCRIPT_DIR/validate_w03c2c3a.py" "$EVIDENCE/c3a-regression" \
  "$EVIDENCE/bin/koala-job-volume-success-fixture" | \
  tee "$EVIDENCE/c3a-regression/validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w03c2c3b.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c3b/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c3b.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"; xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup; trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
