#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${1:-$ROOT/.artifacts/f02/runtime}"
BIN="${KOALA_C09C_BIN:-}"
if [ -z "$BIN" ]; then
  BIN="$(find "$ROOT/.artifacts/c09c/evidence" -path '*/bin/koala-lifecycle-fixture' \
    -type f -print 2>/dev/null | sort | tail -1)"
fi
test -x "$BIN"
BIN="$(CDPATH= cd -- "$(dirname -- "$BIN")" && pwd)/$(basename -- "$BIN")"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SHORT="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c09c/evidence/session-$STAMP"
RUN_ROOT="$ROOT/.artifacts/c09c/s/$SHORT/a"
POINTER="$ROOT/.artifacts/c09c/session-current.json"
IDENTIFIER="dev.koala.lifecycle-fixture"
UID_VALUE="$(id -u)"
LABEL="dev.koala.c09c.session.$SHORT"
SERVICE="gui/$UID_VALUE/$LABEL"
PLIST="$EVIDENCE/$LABEL.plist"
mkdir -p "$EVIDENCE" "$RUN_ROOT"
chmod 700 "$EVIDENCE" "$RUN_ROOT"

codesign --verify --deep --strict "$BIN"
"$BIN" verify-executable --executable "$BIN" --code-identifier "$IDENTIFIER" \
  >"$EVIDENCE/executable-verification.json"
"$BIN" prepare --root "$RUN_ROOT" --f02 "$F02" --executable "$BIN" \
  --code-identifier "$IDENTIFIER" >"$EVIDENCE/prepare.json"

cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$BIN</string><string>manager</string>
    <string>--root</string><string>$RUN_ROOT</string>
  </array>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key><false/>
  <key>AbandonProcessGroup</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ExitTimeOut</key><integer>20</integer>
  <key>ThrottleInterval</key><integer>1</integer>
  <key>StandardOutPath</key><string>$RUN_ROOT/manager.stdout.log</string>
  <key>StandardErrorPath</key><string>$RUN_ROOT/manager.stderr.log</string>
</dict></plist>
EOF
plutil -lint "$PLIST" >/dev/null
launchctl bootstrap "gui/$UID_VALUE" "$PLIST"
cleanup() { launchctl bootout "$SERVICE" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM
launchctl kickstart -p "$SERVICE" >"$EVIDENCE/pre-logout-manager.pid"

count=0
while [ "$count" -lt 400 ]; do
  if "$BIN" status --root "$RUN_ROOT" >"$EVIDENCE/pre-logout-status.json.tmp" 2>/dev/null &&
     python3 - "$EVIDENCE/pre-logout-status.json.tmp" <<'PY' 2>/dev/null
import json, sys
raise SystemExit(json.load(open(sys.argv[1]))["response"]["phase"] != "ready")
PY
  then
    mv "$EVIDENCE/pre-logout-status.json.tmp" "$EVIDENCE/pre-logout-status.json"
    break
  fi
  count=$((count + 1)); sleep 0.1
done
test -f "$EVIDENCE/pre-logout-status.json"
count=0
while [ "$count" -lt 100 ]; do
  if [ -f "$RUN_ROOT/manager-report.json" ]; then break; fi
  count=$((count + 1)); sleep 0.1
done
test -f "$RUN_ROOT/manager-report.json"
RUN_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runID"])' "$EVIDENCE/prepare.json")"
JOURNAL="$RUN_ROOT/runtime/$RUN_ID/events.jsonl"
cp "$RUN_ROOT/manager-report.json" "$EVIDENCE/pre-logout-manager-report.json"
cp "$JOURNAL" "$EVIDENCE/pre-logout-journal.jsonl"
python3 - "$JOURNAL" >"$EVIDENCE/pre-logout-start-count.txt" <<'PY'
import json, sys
print(sum(json.loads(line)["kind"] == "starting" for line in open(sys.argv[1])))
PY
stat -f '%d:%i:%z' "$RUN_ROOT/persistent/writable.ext4" \
  >"$EVIDENCE/pre-logout-disk-identity.txt"
"$BIN" lease-check --root "$RUN_ROOT" >"$EVIDENCE/pre-logout-lease.json"
launchctl print "$SERVICE" >"$EVIDENCE/pre-logout-service.txt"
launchctl print "gui/$UID_VALUE" >"$EVIDENCE/pre-logout-domain.txt"
pmset -g assertions >"$EVIDENCE/pre-logout-power-assertions.txt"

python3 - "$POINTER" "$EVIDENCE" "$RUN_ROOT" "$LABEL" "$PLIST" "$BIN" <<'PY'
import json, sys
keys = ("evidence", "runRoot", "label", "plist", "binary")
open(sys.argv[1], "w").write(json.dumps(dict(zip(keys, sys.argv[2:])), indent=2) + "\n")
PY
chmod 600 "$POINTER"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
