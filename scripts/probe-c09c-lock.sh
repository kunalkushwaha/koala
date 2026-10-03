#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
POINTER="$ROOT/.artifacts/c09c/session-current.json"
EVIDENCE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["evidence"])' "$POINTER")"
RUN_ROOT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runRoot"])' "$POINTER")"
BIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["binary"])' "$POINTER")"
SAMPLES="${KOALA_C09C_LOCK_SAMPLES:-90}"
observed=false
for index in $(jot "$SAMPLES" 1); do
  ioreg -n Root -d1 >"$EVIDENCE/lock-sample-$index.txt"
  if rg -q 'CGSSessionScreenIsLocked"=Yes|CGSSessionScreenIsLocked.*true' \
    "$EVIDENCE/lock-sample-$index.txt"; then observed=true; fi
  "$BIN" status --root "$RUN_ROOT" >"$EVIDENCE/lock-status-$index.json"
  sleep 1
done
"$BIN" status --root "$RUN_ROOT" >"$EVIDENCE/post-lock-status.json"
echo "$observed" >"$EVIDENCE/lock-observed.txt"
python3 - "$EVIDENCE" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
before = json.loads((root / "pre-logout-status.json").read_text())
after = json.loads((root / "post-lock-status.json").read_text())
fields = ("runID", "workerInstanceID", "pid", "processStartIdentity")
assert tuple(before["process"][key] for key in fields) == tuple(
    after["process"][key] for key in fields)
assert (root / "lock-observed.txt").read_text().strip() == "true"
print("C09C lock probe passed")
PY
