#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
PACKAGE="$ROOT/Experiments/F02"
OUTPUT_ROOT="${KOALA_F02_OUT:-$ROOT/.artifacts/f02}"
SCRATCH="$OUTPUT_ROOT/build"
CACHE="$OUTPUT_ROOT/cache"
CONFIG="$OUTPUT_ROOT/config"
SECURITY="$OUTPUT_ROOT/security"
CLANG_CACHE="$OUTPUT_ROOT/clang-module-cache"
BIN="$OUTPUT_ROOT/bin"

mkdir -p "$SCRATCH" "$CACHE" "$CONFIG" "$SECURITY" "$CLANG_CACHE" "$BIN"
COMMON=(
  --package-path "$PACKAGE"
  --scratch-path "$SCRATCH"
  --cache-path "$CACHE"
  --config-path "$CONFIG"
  --security-path "$SECURITY"
  --disable-sandbox
  --configuration release
)

CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift build "${COMMON[@]}" \
  --product koala-f02 >&2
SWIFT_BIN="$(CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift build "${COMMON[@]}" --show-bin-path)"
cp "$SWIFT_BIN/koala-f02" "$BIN/koala-f02"
codesign --force --sign - --timestamp=none \
  --entitlements "$PACKAGE/vz.entitlements" "$BIN/koala-f02" >&2
codesign --verify --strict --verbose=2 "$BIN/koala-f02" >&2
echo "$BIN/koala-f02"
