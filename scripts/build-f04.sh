#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
PACKAGE="$ROOT/Experiments/F04"
OUTPUT_ROOT="${KOALA_F04_OUT:-$ROOT/.artifacts/f04}"
SCRATCH="$OUTPUT_ROOT/build"
CLANG_CACHE="$OUTPUT_ROOT/clang-module-cache"
BIN="$OUTPUT_ROOT/bin"

mkdir -p "$SCRATCH" "$CLANG_CACHE" "$BIN"
COMMON=(
  --package-path "$PACKAGE"
  --scratch-path "$SCRATCH"
  --cache-path "$ROOT/.artifacts/f02/cache"
  --config-path "$ROOT/.artifacts/f02/config"
  --security-path "$ROOT/.artifacts/f02/security"
  --disable-sandbox
  --configuration release
)

CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift build "${COMMON[@]}" --product koala-f04 >&2
SWIFT_BIN="$(CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift build "${COMMON[@]}" --show-bin-path)"
cp "$SWIFT_BIN/koala-f04" "$BIN/koala-f04"
codesign --force --sign - --timestamp=none --entitlements "$PACKAGE/vz.entitlements" "$BIN/koala-f04" >&2
codesign --verify --strict --verbose=2 "$BIN/koala-f04" >&2
echo "$BIN/koala-f04"
