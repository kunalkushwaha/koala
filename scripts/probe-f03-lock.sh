#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
POINTER="$ROOT/.artifacts/f03/session-current.json"
EVIDENCE_DIR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["evidence"])' "$POINTER")"
RUN_DIR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runDirectory"])' "$POINTER")"
F03_BIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binary"])' "$POINTER")"

observed=false
SAMPLES="${KOALA_F03_LOCK_SAMPLES:-90}"
for index in $(jot "$SAMPLES" 1); do
  ioreg -n Root -d1 > "$EVIDENCE_DIR/lock-sample-$index.txt"
  if rg -q 'CGSSessionScreenIsLocked"=Yes|CGSSessionScreenIsLocked.*true' \
    "$EVIDENCE_DIR/lock-sample-$index.txt"; then
    observed=true
  fi
  "$F03_BIN" status --run-dir "$RUN_DIR" > "$EVIDENCE_DIR/lock-status-$index.json"
  sleep 1
done
"$F03_BIN" status --run-dir "$RUN_DIR" > "$EVIDENCE_DIR/post-lock-status.json"
echo "$observed" > "$EVIDENCE_DIR/lock-observed.txt"
python3 - "$EVIDENCE_DIR" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
before = json.loads((root / "pre-lock-status.json").read_text())
after = json.loads((root / "post-lock-status.json").read_text())
assert (before["runID"], before["workerPID"], before["helperPID"]) == (
    after["runID"], after["workerPID"], after["helperPID"]
)
assert (root / "lock-observed.txt").read_text().strip() == "true"
print("F03 lock probe passed")
PY
