#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F06_OUT:-$ROOT/.artifacts/f06}"
RUNTIME="${KOALA_F02_RUNTIME:-$ROOT/.artifacts/f02/runtime}"
BIN="$($ROOT/scripts/build-f06.sh)"
EVIDENCE="$OUTPUT_ROOT/evidence/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVIDENCE"

"$BIN/koala-f06" run \
  --artifact-dir "$RUNTIME" \
  --helper "$BIN/koala-net" \
  --evidence-dir "$EVIDENCE" \
  > "$EVIDENCE/stdout.json" \
  2> "$EVIDENCE/stderr.log"

"$ROOT/scripts/validate_f06.py" "$EVIDENCE" | tee "$EVIDENCE/validation.json"
printf '%s\n' "$EVIDENCE"
