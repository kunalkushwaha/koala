#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARTIFACT_DIR="${1:-$ROOT/.artifacts/f02/runtime}"
EVIDENCE_ROOT="${2:-$ROOT/.artifacts/f03/evidence}"
F03_BIN="${KOALA_F03_BIN:-}"
if [ -z "$F03_BIN" ]; then F03_BIN="$($ROOT/scripts/build-f03.sh)"; fi
F03_BIN="$(CDPATH= cd -- "$(dirname -- "$F03_BIN")" && pwd)/$(basename -- "$F03_BIN")"

UID_VALUE="$(id -u)"
RUN_TAG="$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE_DIR="$EVIDENCE_ROOT/session-$RUN_TAG"
RUN_DIR="$ROOT/.artifacts/f03/r/s-${RUN_TAG:0:12}"
LABEL="dev.koala.f03.session.$RUN_TAG"
PLIST="$EVIDENCE_DIR/$LABEL.plist"
SERVICE="gui/$UID_VALUE/$LABEL"
POINTER="$ROOT/.artifacts/f03/session-current.json"
mkdir -p "$EVIDENCE_DIR" "$RUN_DIR"
chmod 700 "$RUN_DIR"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$F03_BIN</string><string>manager</string>
    <string>--run-dir</string><string>$RUN_DIR</string>
    <string>--executable</string><string>$F03_BIN</string>
  </array>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key><false/>
  <key>AbandonProcessGroup</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ExitTimeOut</key><integer>10</integer>
  <key>StandardOutPath</key><string>$RUN_DIR/manager.stdout.log</string>
  <key>StandardErrorPath</key><string>$RUN_DIR/manager.stderr.log</string>
</dict></plist>
EOF
plutil -lint "$PLIST" >/dev/null
"$F03_BIN" authorize --run-dir "$RUN_DIR" --artifact-dir "$ARTIFACT_DIR" \
  > "$EVIDENCE_DIR/authorization.json"
launchctl bootstrap "gui/$UID_VALUE" "$PLIST"
launchctl kickstart -p "$SERVICE" > "$EVIDENCE_DIR/manager.pid"

count=0
while [ "$count" -lt 300 ]; do
  if "$F03_BIN" status --run-dir "$RUN_DIR" > "$EVIDENCE_DIR/pre-lock-status.json.tmp" \
    2>/dev/null; then
    mv "$EVIDENCE_DIR/pre-lock-status.json.tmp" "$EVIDENCE_DIR/pre-lock-status.json"
    break
  fi
  count=$((count + 1))
  sleep 0.1
done
test -f "$EVIDENCE_DIR/pre-lock-status.json"
launchctl print "gui/$UID_VALUE" > "$EVIDENCE_DIR/pre-logout-domain.txt"
launchctl print "$SERVICE" > "$EVIDENCE_DIR/pre-logout-service.txt"
pmset -g assertions > "$EVIDENCE_DIR/pre-lock-power-assertions.txt"

python3 - "$POINTER" "$EVIDENCE_DIR" "$RUN_DIR" "$LABEL" "$PLIST" "$F03_BIN" <<'PY'
import json, sys
keys = ("evidence", "runDirectory", "label", "plist", "binary")
values = sys.argv[2:]
open(sys.argv[1], "w").write(json.dumps(dict(zip(keys, values)), indent=2) + "\n")
PY
chmod 600 "$POINTER"
echo "$EVIDENCE_DIR"
