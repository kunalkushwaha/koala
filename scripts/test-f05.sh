#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F05_OUT:-$ROOT/.artifacts/f05}"
RUNTIME="${KOALA_F02_RUNTIME:-$ROOT/.artifacts/f02/runtime}"
BIN="$($ROOT/scripts/build-f05.sh)"
EVIDENCE="$OUTPUT_ROOT/evidence/$(date -u +%Y%m%dT%H%M%SZ)"
WORK="$EVIDENCE/work"
mkdir -p "$WORK"
"$BIN" run \
  --artifact-dir "$RUNTIME" \
  --work-dir "$WORK" \
  --evidence-dir "$EVIDENCE" \
  > "$EVIDENCE/stdout.json" \
  2> "$EVIDENCE/stderr.log"

"$ROOT/scripts/test-f05-pressure.sh" \
  "$BIN" \
  "$WORK/template-persistent.ext4" \
  "$EVIDENCE"

"$ROOT/scripts/validate_f05.py" \
  "$EVIDENCE/report.json" \
  "$EVIDENCE/enospc-evidence.json" \
  | tee "$EVIDENCE/validation.json"
echo "$EVIDENCE"
