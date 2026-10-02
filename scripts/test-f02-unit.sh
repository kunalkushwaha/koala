#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
PACKAGE="$ROOT/Experiments/F02"
OUTPUT_ROOT="${KOALA_F02_OUT:-$ROOT/.artifacts/f02}"

mkdir -p "$OUTPUT_ROOT/build" "$OUTPUT_ROOT/cache" "$OUTPUT_ROOT/config" \
  "$OUTPUT_ROOT/security" "$OUTPUT_ROOT/clang-module-cache"
CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" xcrun swift test \
  --package-path "$PACKAGE" \
  --scratch-path "$OUTPUT_ROOT/build" \
  --cache-path "$OUTPUT_ROOT/cache" \
  --config-path "$OUTPUT_ROOT/config" \
  --security-path "$OUTPUT_ROOT/security" \
  --disable-sandbox \
  --configuration release
