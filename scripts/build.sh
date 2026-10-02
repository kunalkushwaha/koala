#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F01_OUT:-$ROOT/.artifacts/f01}"
SWIFT_SCRATCH="$OUTPUT_ROOT/build/swift"
SWIFT_CACHE="$OUTPUT_ROOT/build/swift-cache"
SWIFT_CONFIG="$OUTPUT_ROOT/build/swift-config"
SWIFT_SECURITY="$OUTPUT_ROOT/build/swift-security"
CLANG_CACHE="$OUTPUT_ROOT/build/clang-module-cache"
GO_CACHE="$OUTPUT_ROOT/build/go-cache"
BIN_DIR="$OUTPUT_ROOT/bin"
MANIFEST_DIR="$OUTPUT_ROOT/manifests"

mkdir -p \
  "$BIN_DIR" "$MANIFEST_DIR" "$SWIFT_SCRATCH" "$SWIFT_CACHE" \
  "$SWIFT_CONFIG" "$SWIFT_SECURITY" "$CLANG_CACHE" "$GO_CACHE"
python3 "$ROOT/scripts/validate_f01.py" --installed-tools

SWIFT_COMMON=(
  --package-path "$ROOT"
  --scratch-path "$SWIFT_SCRATCH"
  --cache-path "$SWIFT_CACHE"
  --config-path "$SWIFT_CONFIG"
  --security-path "$SWIFT_SECURITY"
  # F01 has no package dependencies or plugins. Cache/config paths remain isolated.
  --disable-sandbox
  --disable-dependency-cache
  --manifest-cache local
  --configuration release
)

CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift test "${SWIFT_COMMON[@]}"
CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift build "${SWIFT_COMMON[@]}" \
  --product koala-harness
SWIFT_BIN_PATH="$(CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" xcrun swift build "${SWIFT_COMMON[@]}" --show-bin-path)"
cp "$SWIFT_BIN_PATH/koala-harness" "$BIN_DIR/koala-harness"

(
  cd "$ROOT/NetworkHelper"
  GOCACHE="$GO_CACHE" GOFLAGS=-mod=readonly go test ./...
  GOCACHE="$GO_CACHE" GOFLAGS=-mod=readonly go build \
    -trimpath \
    -ldflags "-s -w -X main.version=f01" \
    -o "$BIN_DIR/koala-net-stub" \
    ./cmd/koala-net-stub
)

codesign --force --sign - --identifier dev.koala.harness --timestamp=none "$BIN_DIR/koala-harness"
codesign --verify --strict --verbose=2 "$BIN_DIR/koala-harness"

cp "$ROOT/config/dependencies.lock.json" "$MANIFEST_DIR/dependencies.lock.json"
"$BIN_DIR/koala-harness" environment > "$MANIFEST_DIR/host.json"
(
  cd "$OUTPUT_ROOT"
  shasum -a 256 \
    bin/koala-harness \
    bin/koala-net-stub \
    manifests/dependencies.lock.json \
    > manifests/SHA256SUMS
)

{
  uname -a
  sw_vers
  xcodebuild -version
  xcrun --show-sdk-path
  xcrun swift --version
  go version
  python3 --version
  git --version
} > "$MANIFEST_DIR/toolchain.txt" 2>&1

echo "$OUTPUT_ROOT"
