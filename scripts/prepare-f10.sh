#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
VENV="$ROOT/.artifacts/f10/venv"
mkdir -p "$ROOT/.artifacts/f10"
export UV_CACHE_DIR="$ROOT/.artifacts/portable/uv-cache"
if [ ! -x "$VENV/bin/python" ]; then
  uv venv --python python3 "$VENV"
fi
uv pip install --python "$VENV/bin/python" -r "$ROOT/tools/f10-requirements.lock"
printf '%s\n' "$VENV"
