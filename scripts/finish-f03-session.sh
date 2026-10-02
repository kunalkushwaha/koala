#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
POINTER="$ROOT/.artifacts/f03/session-current.json"
EVIDENCE_DIR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["evidence"])' "$POINTER")"
RUN_DIR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runDirectory"])' "$POINTER")"
LABEL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["label"])' "$POINTER")"
PLIST="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["plist"])' "$POINTER")"
F03_BIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binary"])' "$POINTER")"
UID_VALUE="$(id -u)"
SERVICE="gui/$UID_VALUE/$LABEL"

launchctl print "gui/$UID_VALUE" > "$EVIDENCE_DIR/post-login-domain.txt"
if "$F03_BIN" status --run-dir "$RUN_DIR" > "$EVIDENCE_DIR/unexpected-live-status.json" \
  2>/dev/null; then
  echo "true" > "$EVIDENCE_DIR/unexpected-live.txt"
else
  echo "false" > "$EVIDENCE_DIR/unexpected-live.txt"
fi
if pgrep -f -- "$RUN_DIR" > "$EVIDENCE_DIR/post-login-processes.txt"; then
  echo "false" > "$EVIDENCE_DIR/no-autoboot.txt"
else
  echo "true" > "$EVIDENCE_DIR/no-autoboot.txt"
fi
"$F03_BIN" lease-check --run-dir "$RUN_DIR" > "$EVIDENCE_DIR/post-login-lease.json"

launchctl bootstrap "gui/$UID_VALUE" "$PLIST"
launchctl kickstart -p "$SERVICE" > "$EVIDENCE_DIR/post-login-manager.pid"
count=0
while [ "$count" -lt 200 ]; do
  phase="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["phase"])' \
    "$RUN_DIR/state.json" 2>/dev/null || true)"
  if [ "$phase" = "stopped" ] || [ "$phase" = "interrupted" ]; then break; fi
  count=$((count + 1))
  sleep 0.1
done
cp "$RUN_DIR/state.json" "$EVIDENCE_DIR/post-login-state.json"
cp "$RUN_DIR/journal.ndjson" "$EVIDENCE_DIR/session-journal.ndjson"
launchctl print "$SERVICE" > "$EVIDENCE_DIR/post-login-service.txt"
launchctl bootout "$SERVICE"
python3 "$ROOT/scripts/validate_f03.py" --mode session --evidence "$EVIDENCE_DIR"
echo "$EVIDENCE_DIR"
