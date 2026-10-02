#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"

mkdir -p "$ROOT/.artifacts/f05/clang-module-cache"
CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/f05/clang-module-cache" \
  xcrun swift test \
    --package-path "$ROOT/Experiments/F05" \
    --scratch-path "$ROOT/.artifacts/f05/build" \
    --cache-path "$ROOT/.artifacts/f02/cache" \
    --config-path "$ROOT/.artifacts/f02/config" \
    --security-path "$ROOT/.artifacts/f02/security" \
    --disable-sandbox \
    --configuration release
