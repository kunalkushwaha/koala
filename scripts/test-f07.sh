#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F07_OUT:-$ROOT/.artifacts/f07}"
ARTIFACT_DIR="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
BIN="$($ROOT/scripts/build-f07.sh)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
EVIDENCE="$OUTPUT_ROOT/evidence/$STAMP"
mkdir -p "$EVIDENCE"

"$BIN/koala-f07" run \
  --artifact-dir "$ARTIFACT_DIR" \
  --dedicated-helper "$BIN/koala-net" \
  --shared-helper "$BIN/koala-net-shared" \
  --evidence-dir "$EVIDENCE"
"$ROOT/scripts/validate_f07.py" "$EVIDENCE"
printf '%s\n' "$EVIDENCE"
