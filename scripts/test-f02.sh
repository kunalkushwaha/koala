#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARTIFACT_DIR="${1:-$ROOT/.artifacts/f02/runtime}"
EVIDENCE_DIR="${2:-$ROOT/.artifacts/f02/evidence}"

F02_BIN="${KOALA_F02_BIN:-}"
if [ -z "$F02_BIN" ]; then
  F02_BIN="$($ROOT/scripts/build-f02.sh)"
fi
if [ ! -x "$F02_BIN" ]; then
  echo "F02 binary is not executable: $F02_BIN" >&2
  exit 1
fi
mkdir -p "$EVIDENCE_DIR"
"$F02_BIN" validate --artifact-dir "$ARTIFACT_DIR" > "$EVIDENCE_DIR/handshake.json"
if "$F02_BIN" compatibility-check --artifact-dir "$ARTIFACT_DIR" --major 99 \
  > "$EVIDENCE_DIR/incompatible.stdout" 2> "$EVIDENCE_DIR/incompatible.stderr"; then
  echo "incompatible protocol was accepted" >&2
  exit 1
fi
"$F02_BIN" run --artifact-dir "$ARTIFACT_DIR" --evidence-dir "$EVIDENCE_DIR"
python3 "$ROOT/scripts/validate_f02.py" \
  --artifacts "$ARTIFACT_DIR" \
  --evidence "$EVIDENCE_DIR"
