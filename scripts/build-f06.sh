#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F06_OUT:-$ROOT/.artifacts/f06}"
SWIFT_PACKAGE="$ROOT/Experiments/F06"
GO_PACKAGE="$ROOT/NetworkHelper"
BIN="$OUTPUT_ROOT/bin"
mkdir -p "$BIN" "$OUTPUT_ROOT/build" "$OUTPUT_ROOT/clang-module-cache" \
  "$ROOT/.artifacts/portable/go-cache" "$ROOT/.artifacts/portable/go-mod"

GOCACHE="$ROOT/.artifacts/portable/go-cache" \
GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$GO_PACKAGE" build -trimpath -ldflags '-s -w' -o "$BIN/koala-net" ./cmd/koala-net
codesign --force --sign - --timestamp=none "$BIN/koala-net" >&2

COMMON=(
  --package-path "$SWIFT_PACKAGE"
  --scratch-path "$OUTPUT_ROOT/build"
  --cache-path "$ROOT/.artifacts/f02/cache"
  --config-path "$ROOT/.artifacts/f02/config"
  --security-path "$ROOT/.artifacts/f02/security"
  --disable-sandbox
  --configuration release
)
CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" xcrun swift build "${COMMON[@]}" --product koala-f06 >&2
SWIFT_BIN="$(CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" xcrun swift build "${COMMON[@]}" --show-bin-path)"
cp "$SWIFT_BIN/koala-f06" "$BIN/koala-f06"
codesign --force --sign - --timestamp=none --entitlements "$SWIFT_PACKAGE/vz.entitlements" "$BIN/koala-f06" >&2
codesign --verify --strict --verbose=2 "$BIN/koala-f06" >&2
codesign --verify --strict --verbose=2 "$BIN/koala-net" >&2
shasum -a 256 "$BIN/koala-f06" "$BIN/koala-net" > "$OUTPUT_ROOT/binary-sha256.txt"
printf '%s\n' "$BIN"
