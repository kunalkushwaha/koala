#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${1:-$ROOT/.artifacts/f02/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
SHORT="${TOKEN:0:8}"
EVIDENCE="$ROOT/.artifacts/c09c/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c09c/build"
RUN_A="$ROOT/.artifacts/c09c/r/$SHORT/a"
RUN_B="$ROOT/.artifacts/c09c/r/$SHORT/b"
IDENTIFIER="dev.koala.lifecycle-fixture"
UID_VALUE="$(id -u)"
LABEL_A="dev.koala.c09c.a.$SHORT"
LABEL_B="dev.koala.c09c.b.$SHORT"
SERVICE_A="gui/$UID_VALUE/$LABEL_A"
SERVICE_B="gui/$UID_VALUE/$LABEL_B"
PLIST_A="$EVIDENCE/$LABEL_A.plist"
PLIST_B="$EVIDENCE/$LABEL_B.plist"
BIN="$EVIDENCE/bin/koala-lifecycle-fixture"
WORKER_A=""
WORKER_B=""

mkdir -p "$EVIDENCE/bin" "$RUN_A" "$RUN_B"
chmod 700 "$EVIDENCE" "$RUN_A" "$RUN_B"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c09c/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c09c/swiftpm-module-cache"

wait_status() {
  local run_root="$1" output="$2" count=0
  while [ "$count" -lt 400 ]; do
    if "$BIN" status --root "$run_root" >"$output.tmp" 2>/dev/null; then
      mv "$output.tmp" "$output"
      return 0
    fi
    count=$((count + 1)); sleep 0.1
  done
  echo "timed out waiting for authenticated worker status" >&2
  return 1
}

wait_report() {
  local run_root="$1" expected_started="$2" count=0
  while [ "$count" -lt 400 ]; do
    if python3 - "$run_root/manager-report.json" "$expected_started" <<'PY' 2>/dev/null
import json, sys
value = json.load(open(sys.argv[1]))
raise SystemExit(value.get("started") is not (sys.argv[2] == "true"))
PY
    then return 0; fi
    count=$((count + 1)); sleep 0.1
  done
  echo "timed out waiting for manager report" >&2
  return 1
}

wait_dead() {
  local pid="$1" count=0
  while [ "$count" -lt 300 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then return 0; fi
    count=$((count + 1)); sleep 0.1
  done
  echo "process $pid remained alive" >&2
  return 1
}

wait_lease() {
  local run_root="$1" expected="$2" output="$3" count=0
  while [ "$count" -lt 300 ]; do
    if "$BIN" lease-check --root "$run_root" >"$output.tmp" 2>/dev/null &&
       python3 - "$output.tmp" "$expected" <<'PY' 2>/dev/null
import json, sys
raise SystemExit(json.load(open(sys.argv[1]))["available"] is not (sys.argv[2] == "true"))
PY
    then mv "$output.tmp" "$output"; return 0; fi
    count=$((count + 1)); sleep 0.1
  done
  echo "timed out waiting for lease state $expected" >&2
  return 1
}

write_plist() {
  local label="$1" run_root="$2" plist="$3"
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array>
    <string>$BIN</string><string>manager</string>
    <string>--root</string><string>$run_root</string>
  </array>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key><false/>
  <key>AbandonProcessGroup</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ExitTimeOut</key><integer>20</integer>
  <key>ThrottleInterval</key><integer>1</integer>
  <key>StandardOutPath</key><string>$run_root/manager.stdout.log</string>
  <key>StandardErrorPath</key><string>$run_root/manager.stderr.log</string>
</dict></plist>
EOF
  plutil -lint "$plist" >/dev/null
}

snapshot_db() {
  local run_root="$1" prefix="$2"
  sqlite3 -json "$run_root/state/state.sqlite3" \
    "select id,observed_state from vms order by id" >"$EVIDENCE/$prefix-vms.json"
  sqlite3 -json "$run_root/state/state.sqlite3" \
    "select id,owner_pid,owner_start_identity,termination_confirmed_at,termination_evidence,last_ingested_sequence from runs order by id" >"$EVIDENCE/$prefix-runs.json"
  sqlite3 -json "$run_root/state/state.sqlite3" \
    "select run_id,sum(case when released_at is null then bytes else 0 end) live_bytes from reservations group by run_id" >"$EVIDENCE/$prefix-reservations.json"
  sqlite3 -json "$run_root/state/state.sqlite3" \
    "select run_id,released_at from leases order by id" >"$EVIDENCE/$prefix-leases.json"
}

cleanup() {
  launchctl bootout "$SERVICE_A" >/dev/null 2>&1 || true
  launchctl bootout "$SERVICE_B" >/dev/null 2>&1 || true
  if [ -n "$WORKER_A" ]; then kill -TERM "$WORKER_A" >/dev/null 2>&1 || true; fi
  if [ -n "$WORKER_B" ]; then kill -TERM "$WORKER_B" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT INT TERM

test -f "$F02/vmlinux.container"
test -f "$F02/init.ext4"
test -f "$F02/base.ext4"
test -f "$F02/writable.ext4"
cmp "$ROOT/docs/contracts/state.sql" "$ROOT/Sources/KoalaCore/Resources/state-v1.sql"
swift test --disable-sandbox --scratch-path "$BUILD" --no-parallel 2>&1 | \
  tee "$EVIDENCE/swift-test.txt"
swift build --disable-sandbox --product koala-lifecycle-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
cp "$BUILD/arm64-apple-macosx/debug/koala-lifecycle-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier "$IDENTIFIER" \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN" 2>"$EVIDENCE/codesign-verify.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" 2>"$EVIDENCE/codesign-display.txt"

"$BIN" prepare --root "$RUN_A" --f02 "$F02" --executable "$BIN" \
  --code-identifier "$IDENTIFIER" >"$EVIDENCE/prepare-a.json"
"$BIN" prepare --root "$RUN_B" --f02 "$F02" --executable "$BIN" \
  --code-identifier "$IDENTIFIER" >"$EVIDENCE/prepare-b.json"
write_plist "$LABEL_A" "$RUN_A" "$PLIST_A"
write_plist "$LABEL_B" "$RUN_B" "$PLIST_B"

launchctl bootstrap "gui/$UID_VALUE" "$PLIST_A"
launchctl kickstart -p "$SERVICE_A" >"$EVIDENCE/manager-a-initial.pid"
wait_report "$RUN_A" true
cp "$RUN_A/manager-report.json" "$EVIDENCE/manager-a-initial-report.json"
wait_status "$RUN_A" "$EVIDENCE/a-initial-status.json"
wait_lease "$RUN_A" false "$EVIDENCE/a-initial-lease.json"
"$BIN" status --root "$RUN_A" >"$EVIDENCE/a-cli-status.json"
sleep 1
"$BIN" status --root "$RUN_A" >"$EVIDENCE/a-post-cli-status.json"
WORKER_A="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["process"]["pid"])' "$EVIDENCE/a-initial-status.json")"
launchctl print "$SERVICE_A" >"$EVIDENCE/launchctl-a-initial.txt"
ps -axo pid,ppid,pgid,state,pri,nice,command >"$EVIDENCE/processes-initial.txt"
pmset -g assertions >"$EVIDENCE/power-assertions.txt"
cp "$RUN_A/runtime/$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runID"])' "$EVIDENCE/prepare-a.json")/events.jsonl" \
  "$EVIDENCE/a-journal-before-manager-crash.jsonl"

launchctl kill SIGKILL "$SERVICE_A"
sleep 1
wait_status "$RUN_A" "$EVIDENCE/a-after-manager-crash-status.json"
wait_lease "$RUN_A" false "$EVIDENCE/a-after-manager-crash-lease.json"
rm -f "$RUN_A/manager-report.json"
launchctl kickstart -p "$SERVICE_A" >"$EVIDENCE/manager-a-replacement.pid"
wait_report "$RUN_A" false
cp "$RUN_A/manager-report.json" "$EVIDENCE/manager-a-replacement-report.json"
wait_status "$RUN_A" "$EVIDENCE/a-reattached-status.json"
launchctl print "$SERVICE_A" >"$EVIDENCE/launchctl-a-reattached.txt"

launchctl bootout "$SERVICE_A"
wait_dead "$WORKER_A"
wait_lease "$RUN_A" true "$EVIDENCE/a-explicit-stop-lease.json"
snapshot_db "$RUN_A" a-stopped
cp "$RUN_A/runtime/$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runID"])' "$EVIDENCE/prepare-a.json")/events.jsonl" \
  "$EVIDENCE/a-final-journal.jsonl"

launchctl bootstrap "gui/$UID_VALUE" "$PLIST_B"
launchctl kickstart -p "$SERVICE_B" >"$EVIDENCE/manager-b-initial.pid"
wait_report "$RUN_B" true
cp "$RUN_B/manager-report.json" "$EVIDENCE/manager-b-initial-report.json"
wait_status "$RUN_B" "$EVIDENCE/b-initial-status.json"
WORKER_B="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["process"]["pid"])' "$EVIDENCE/b-initial-status.json")"
kill -9 "$WORKER_B"
wait_dead "$WORKER_B"
wait_lease "$RUN_B" true "$EVIDENCE/b-worker-crash-lease.json"
launchctl kill SIGKILL "$SERVICE_B"
sleep 1
rm -f "$RUN_B/manager-report.json"
launchctl kickstart -p "$SERVICE_B" >"$EVIDENCE/manager-b-recovery.pid"
wait_report "$RUN_B" false
cp "$RUN_B/manager-report.json" "$EVIDENCE/manager-b-recovery-report.json"
snapshot_db "$RUN_B" b-recovered
launchctl print "$SERVICE_B" >"$EVIDENCE/launchctl-b-recovered.txt"
launchctl bootout "$SERVICE_B"

sqlite3 "$RUN_A/state/state.sqlite3" "pragma integrity_check; pragma foreign_key_check;" \
  >"$EVIDENCE/a-sqlite-check.txt"
sqlite3 "$RUN_B/state/state.sqlite3" "pragma integrity_check; pragma foreign_key_check;" \
  >"$EVIDENCE/b-sqlite-check.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
shasum -a 256 "$BIN" >"$EVIDENCE/fixture-sha256.txt"
python3 "$SCRIPT_DIR/validate_c09c.py" "$EVIDENCE" "$ROOT" | tee "$EVIDENCE/validator.stdout"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
