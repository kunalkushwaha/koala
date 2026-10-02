#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
VENV="$ROOT/.artifacts/f10/venv"
if [ ! -x "$VENV/bin/python" ]; then
  echo "F10 validator environment missing; run scripts/prepare-f10.sh" >&2
  exit 1
fi

"$ROOT/scripts/generate-f10-contracts.py" --check
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/f10/evidence/$STAMP"
mkdir -p "$EVIDENCE"
"$VENV/bin/python" "$ROOT/scripts/validate_f10.py" "$EVIDENCE"
shasum -a 256 "$ROOT/tools/f10-requirements.lock" \
  > "$EVIDENCE/validator-lock-sha256.txt"
shasum -a 256 "$ROOT/docs/contracts/generated/contract-manifest.json" \
  > "$EVIDENCE/contract-manifest-sha256.txt"
UV_CACHE_DIR="$ROOT/.artifacts/portable/uv-cache" \
  uv pip freeze --python "$VENV/bin/python" > "$EVIDENCE/validator-packages.txt"
printf '%s\n' "$EVIDENCE"
