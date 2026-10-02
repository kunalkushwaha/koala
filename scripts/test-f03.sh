#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARTIFACT_DIR="${1:-$ROOT/.artifacts/f02/runtime}"
EVIDENCE_ROOT="${2:-$ROOT/.artifacts/f03/evidence}"
F03_BIN="${KOALA_F03_BIN:-}"
if [ -z "$F03_BIN" ]; then
  F03_BIN="$($ROOT/scripts/build-f03.sh)"
fi
F03_BIN="$(CDPATH= cd -- "$(dirname -- "$F03_BIN")" && pwd)/$(basename -- "$F03_BIN")"

UID_VALUE="$(id -u)"
RUN_TAG="$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE_DIR="$EVIDENCE_ROOT/crash-$RUN_TAG"
RUN_BASE="$ROOT/.artifacts/f03/r"
RUN_ONE="$RUN_BASE/a-${RUN_TAG:0:12}"
RUN_TWO="$RUN_BASE/b-${RUN_TAG:0:12}"
LABEL_ONE="dev.koala.f03.a.${RUN_TAG}"
LABEL_TWO="dev.koala.f03.b.${RUN_TAG}"
PLIST_ONE="$EVIDENCE_DIR/$LABEL_ONE.plist"
PLIST_TWO="$EVIDENCE_DIR/$LABEL_TWO.plist"
SERVICE_ONE="gui/$UID_VALUE/$LABEL_ONE"
SERVICE_TWO="gui/$UID_VALUE/$LABEL_TWO"
mkdir -p "$EVIDENCE_DIR" "$RUN_ONE" "$RUN_TWO"
chmod 700 "$RUN_ONE" "$RUN_TWO"

write_plist() {
  local label="$1"
  local run_dir="$2"
  local plist="$3"
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$F03_BIN</string><string>manager</string>
    <string>--run-dir</string><string>$run_dir</string>
    <string>--executable</string><string>$F03_BIN</string>
  </array>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key><false/>
  <key>AbandonProcessGroup</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ExitTimeOut</key><integer>10</integer>
  <key>ThrottleInterval</key><integer>1</integer>
  <key>StandardOutPath</key><string>$run_dir/manager.stdout.log</string>
  <key>StandardErrorPath</key><string>$run_dir/manager.stderr.log</string>
</dict>
</plist>
EOF
  plutil -lint "$plist" >/dev/null
}

wait_status() {
  local run_dir="$1"
  local output="$2"
  local count=0
  while [ "$count" -lt 300 ]; do
    if "$F03_BIN" status --run-dir "$run_dir" > "$output.tmp" 2>/dev/null; then
      mv "$output.tmp" "$output"
      return 0
    fi
    count=$((count + 1))
    sleep 0.1
  done
  echo "timed out waiting for authenticated worker status" >&2
  return 1
}

wait_dead() {
  local pid="$1"
  local count=0
  while [ "$count" -lt 200 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then return 0; fi
    count=$((count + 1))
    sleep 0.1
  done
  echo "process $pid remained alive" >&2
  return 1
}

cleanup() {
  launchctl bootout "gui/$UID_VALUE/$LABEL_ONE" >/dev/null 2>&1 || true
  launchctl bootout "gui/$UID_VALUE/$LABEL_TWO" >/dev/null 2>&1 || true
  if [ -f "$RUN_ONE/state.json" ]; then "$F03_BIN" stop --run-dir "$RUN_ONE" >/dev/null 2>&1 || true; fi
  if [ -f "$RUN_TWO/state.json" ]; then "$F03_BIN" stop --run-dir "$RUN_TWO" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT INT TERM

write_plist "$LABEL_ONE" "$RUN_ONE" "$PLIST_ONE"
"$F03_BIN" authorize --run-dir "$RUN_ONE" --artifact-dir "$ARTIFACT_DIR" \
  > "$EVIDENCE_DIR/authorization-one.json"
launchctl bootstrap "gui/$UID_VALUE" "$PLIST_ONE"
launchctl kickstart -p "$SERVICE_ONE" > "$EVIDENCE_DIR/manager-one.pid"
wait_status "$RUN_ONE" "$EVIDENCE_DIR/initial-status.json"
"$F03_BIN" lease-check --run-dir "$RUN_ONE" > "$EVIDENCE_DIR/initial-lease.json"
"$F03_BIN" status --run-dir "$RUN_ONE" > "$EVIDENCE_DIR/cli-status.json"
sleep 1
"$F03_BIN" status --run-dir "$RUN_ONE" > "$EVIDENCE_DIR/post-cli-status.json"
launchctl print "$SERVICE_ONE" > "$EVIDENCE_DIR/launchctl-initial.txt"
pmset -g assertions > "$EVIDENCE_DIR/power-assertions.txt"

MANAGER_ONE="$(cat "$EVIDENCE_DIR/manager-one.pid")"
WORKER_ONE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["workerPID"])' "$EVIDENCE_DIR/initial-status.json")"
HELPER_ONE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["helperPID"])' "$EVIDENCE_DIR/initial-status.json")"
ps -o pid,ppid,pgid,state,pri,nice,command -p "$MANAGER_ONE,$WORKER_ONE,$HELPER_ONE" \
  > "$EVIDENCE_DIR/process-tree-initial.txt"

launchctl kill SIGKILL "$SERVICE_ONE"
sleep 1
wait_status "$RUN_ONE" "$EVIDENCE_DIR/after-manager-crash-status.json"
"$F03_BIN" lease-check --run-dir "$RUN_ONE" > "$EVIDENCE_DIR/after-manager-crash-lease.json"
launchctl kickstart -p "$SERVICE_ONE" > "$EVIDENCE_DIR/manager-replacement.pid"
wait_status "$RUN_ONE" "$EVIDENCE_DIR/reattached-status.json"
sleep 1
cp "$RUN_ONE/journal.ndjson" "$EVIDENCE_DIR/journal-one-before-helper-crash.ndjson"

kill -9 "$HELPER_ONE"
wait_dead "$HELPER_ONE"
"$F03_BIN" status --run-dir "$RUN_ONE" > "$EVIDENCE_DIR/helper-dead-status.json"
launchctl bootout "$SERVICE_ONE"
wait_dead "$WORKER_ONE"
"$F03_BIN" lease-check --run-dir "$RUN_ONE" > "$EVIDENCE_DIR/explicit-stop-lease.json"
cp "$RUN_ONE/state.json" "$EVIDENCE_DIR/explicit-stop-state.json"
cp "$RUN_ONE/journal.ndjson" "$EVIDENCE_DIR/journal-one.ndjson"

write_plist "$LABEL_TWO" "$RUN_TWO" "$PLIST_TWO"
"$F03_BIN" authorize --run-dir "$RUN_TWO" --artifact-dir "$ARTIFACT_DIR" \
  > "$EVIDENCE_DIR/authorization-two.json"
launchctl bootstrap "gui/$UID_VALUE" "$PLIST_TWO"
launchctl kickstart -p "$SERVICE_TWO" > "$EVIDENCE_DIR/manager-two.pid"
wait_status "$RUN_TWO" "$EVIDENCE_DIR/worker-crash-initial-status.json"
WORKER_TWO="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["workerPID"])' "$EVIDENCE_DIR/worker-crash-initial-status.json")"
HELPER_TWO="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["helperPID"])' "$EVIDENCE_DIR/worker-crash-initial-status.json")"
kill -9 "$WORKER_TWO"
wait_dead "$WORKER_TWO"
wait_dead "$HELPER_TWO"
"$F03_BIN" lease-check --run-dir "$RUN_TWO" > "$EVIDENCE_DIR/worker-crash-lease.json"
launchctl kill SIGTERM "$SERVICE_TWO"
sleep 1
launchctl kickstart -p "$SERVICE_TWO" > "$EVIDENCE_DIR/manager-two-reconcile.pid"
count=0
while [ "$count" -lt 200 ]; do
  if python3 -c 'import json,sys; raise SystemExit(json.load(open(sys.argv[1]))["phase"] != "interrupted")' \
    "$RUN_TWO/state.json" 2>/dev/null; then break; fi
  count=$((count + 1))
  sleep 0.1
done
cp "$RUN_TWO/state.json" "$EVIDENCE_DIR/post-worker-crash-state.json"
launchctl kill SIGTERM "$SERVICE_TWO"
sleep 1
launchctl kickstart -p "$SERVICE_TWO" > "$EVIDENCE_DIR/manager-two-no-autoboot.pid"
sleep 1
cp "$RUN_TWO/journal.ndjson" "$EVIDENCE_DIR/journal-two.ndjson"
launchctl print "$SERVICE_TWO" > "$EVIDENCE_DIR/launchctl-reconciled.txt"
launchctl bootout "$SERVICE_TWO"

python3 "$ROOT/scripts/validate_f03.py" --mode crash --evidence "$EVIDENCE_DIR"
echo "$EVIDENCE_DIR"
