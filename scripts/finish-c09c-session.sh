#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
POINTER="$ROOT/.artifacts/c09c/session-current.json"
EVIDENCE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["evidence"])' "$POINTER")"
RUN_ROOT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runRoot"])' "$POINTER")"
LABEL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["label"])' "$POINTER")"
PLIST="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["plist"])' "$POINTER")"
BIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binary"])' "$POINTER")"
UID_VALUE="$(id -u)"
SERVICE="gui/$UID_VALUE/$LABEL"
RUN_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runID"])' "$EVIDENCE/prepare.json")"
JOURNAL="$RUN_ROOT/runtime/$RUN_ID/events.jsonl"

launchctl print "gui/$UID_VALUE" >"$EVIDENCE/post-login-domain.txt"
if "$BIN" status --root "$RUN_ROOT" >"$EVIDENCE/unexpected-live-status.json" 2>/dev/null; then
  echo true >"$EVIDENCE/unexpected-live.txt"
else
  echo false >"$EVIDENCE/unexpected-live.txt"
fi
if pgrep -f -- "$RUN_ROOT" >"$EVIDENCE/post-login-processes.txt"; then
  echo false >"$EVIDENCE/no-autoboot-before-manager.txt"
else
  echo true >"$EVIDENCE/no-autoboot-before-manager.txt"
fi
"$BIN" lease-check --root "$RUN_ROOT" >"$EVIDENCE/post-login-lease.json"
stat -f '%d:%i:%z' "$RUN_ROOT/persistent/writable.ext4" \
  >"$EVIDENCE/post-login-disk-identity.txt"

launchctl bootstrap "gui/$UID_VALUE" "$PLIST"
launchctl kickstart -p "$SERVICE" >"$EVIDENCE/post-login-manager.pid"
count=0
while [ "$count" -lt 300 ]; do
  if python3 - "$RUN_ROOT/manager-report.json" <<'PY' 2>/dev/null
import json, sys
raise SystemExit(json.load(open(sys.argv[1])).get("started") is not False)
PY
  then break; fi
  count=$((count + 1)); sleep 0.1
done
cp "$RUN_ROOT/manager-report.json" "$EVIDENCE/post-login-manager-report.json"
sqlite3 -json "$RUN_ROOT/state/state.sqlite3" \
  "select id,observed_state from vms order by id" >"$EVIDENCE/post-login-vms.json"
sqlite3 -json "$RUN_ROOT/state/state.sqlite3" \
  "select id,termination_confirmed_at,termination_evidence,last_ingested_sequence from runs order by id" \
  >"$EVIDENCE/post-login-runs.json"
cp "$JOURNAL" "$EVIDENCE/post-login-journal.jsonl"
python3 - "$JOURNAL" >"$EVIDENCE/post-login-start-count.txt" <<'PY'
import json, sys
print(sum(json.loads(line)["kind"] == "starting" for line in open(sys.argv[1])))
PY
launchctl print "$SERVICE" >"$EVIDENCE/post-login-service.txt"
launchctl bootout "$SERVICE"
if [[ ! -f "$EVIDENCE/lock-observed.txt" ]]; then
  WORKER_PID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["process"]["pid"])' \
    "$EVIDENCE/pre-logout-status.json")"
  LOG_START="$(stat -f '%SB' -t '%Y-%m-%d %H:%M:%S' "$EVIDENCE/pre-logout-status.json")"
  LOG_END="$(date '+%Y-%m-%d %H:%M:%S')"
  LOG_PREDICATE="(process == \"loginwindow\" AND (eventMessage CONTAINS \"sessionUnlocked : 0\" OR eventMessage CONTAINS \"sessionUnlocked : 1\" OR eventMessage CONTAINS \"Received a kAELogOutEvent\" OR eventMessage CONTAINS \"logout state: LogoutComplete\")) OR (process == \"launchd\" AND eventMessage CONTAINS \"removing active service: $LABEL\") OR (process == \"runningboardd\" AND eventMessage CONTAINS \":$WORKER_PID] termination reported by proc_exit\")"
  /usr/bin/log show --start "$LOG_START" --end "$LOG_END" --style compact --info \
    --predicate "$LOG_PREDICATE" >"$EVIDENCE/system-session-transition.log"
fi
python3 "$SCRIPT_DIR/validate_c09c_session.py" "$EVIDENCE" | tee "$EVIDENCE/session-validator.stdout"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
