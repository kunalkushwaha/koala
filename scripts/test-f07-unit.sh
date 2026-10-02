#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F07_OUT:-$ROOT/.artifacts/f07}"
mkdir -p "$OUTPUT_ROOT/clang-module-cache" "$ROOT/.artifacts/portable/go-cache" \
  "$ROOT/.artifacts/portable/go-mod"

GOCACHE="$ROOT/.artifacts/portable/go-cache" \
GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" test ./...

CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" \
  xcrun swift test \
    --package-path "$ROOT/Experiments/F07" \
    --scratch-path "$OUTPUT_ROOT/build" \
    --cache-path "$ROOT/.artifacts/f02/cache" \
    --config-path "$ROOT/.artifacts/f02/config" \
    --security-path "$ROOT/.artifacts/f02/security" \
    --disable-sandbox \
    --configuration release

CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/f06/clang-module-cache" \
  xcrun swift test \
    --package-path "$ROOT/Experiments/F06" \
    --scratch-path "$ROOT/.artifacts/f06/build" \
    --cache-path "$ROOT/.artifacts/f02/cache" \
    --config-path "$ROOT/.artifacts/f02/config" \
    --security-path "$ROOT/.artifacts/f02/security" \
    --disable-sandbox \
    --configuration release
