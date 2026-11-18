#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
GO_CACHE="${KOALA_PORTABLE_GO_CACHE:-$ROOT/.artifacts/portable/go-cache}"

mkdir -p "$GO_CACHE"
python3 "$ROOT/scripts/validate_f01.py" --installed-go
# #485 N2: the Swift public suffix table is koala-net's.
python3 "$ROOT/scripts/generate-publicsuffix-swift.py" --check
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/portable/python-cache" \
  python3 -m py_compile "$ROOT/scripts/validate_f01.py"
(
  cd "$ROOT/NetworkHelper"
  test -z "$(gofmt -l .)"
  GOCACHE="$GO_CACHE" GOFLAGS=-mod=readonly go test ./...
)

echo "Portable checks passed"
