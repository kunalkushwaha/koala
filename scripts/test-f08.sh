#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F08_OUT:-$ROOT/.artifacts/f08}"
F02_ROOT="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"

"$SCRIPT_DIR/prepare-f08.sh" >/dev/null
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
EVIDENCE="$OUTPUT_ROOT/evidence/$STAMP"
mkdir -p "$EVIDENCE"
"$OUTPUT_ROOT/bin/koala-f08" run \
  --artifact-dir "$OUTPUT_ROOT/runtime" \
  --f02-artifact-dir "$F02_ROOT" \
  --helper "$OUTPUT_ROOT/bin/koala-net" \
  --evidence-dir "$EVIDENCE"
"$SCRIPT_DIR/validate_f08.py" "$EVIDENCE"
printf '%s\n' "$EVIDENCE"
