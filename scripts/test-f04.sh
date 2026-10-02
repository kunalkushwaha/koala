#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F04_OUT:-$ROOT/.artifacts/f04}"
RUNTIME="${KOALA_F02_RUNTIME:-$ROOT/.artifacts/f02/runtime}"
BIN="$($ROOT/scripts/build-f04.sh)"
EVIDENCE="$OUTPUT_ROOT/evidence/$(date -u +%Y%m%dT%H%M%SZ)"

mkdir -p "$EVIDENCE"
REPORTS=()
for run in 1 2 3; do
  RUN_DIR="$EVIDENCE/run-$run"
  mkdir -p "$RUN_DIR"
  cp -c "$RUNTIME/writable.ext4" "$RUN_DIR/writable.ext4"
  "$BIN" \
    --artifact-dir "$RUNTIME" \
    --writable "$RUN_DIR/writable.ext4" \
    --evidence-dir "$RUN_DIR" \
    > "$RUN_DIR/stdout.json" \
    2> "$RUN_DIR/stderr.log"
  REPORTS+=("$RUN_DIR/report.json")
done

"$ROOT/scripts/validate_f04.py" "${REPORTS[@]}" | tee "$EVIDENCE/validation.json"
echo "$EVIDENCE"
