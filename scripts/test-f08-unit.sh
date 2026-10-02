#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F08_OUT:-$ROOT/.artifacts/f08}"
COMMON=(
  --package-path "$ROOT/Experiments/F08"
  --scratch-path "$OUTPUT_ROOT/build"
  --cache-path "$ROOT/.artifacts/f02/cache"
  --config-path "$ROOT/.artifacts/f02/config"
  --security-path "$ROOT/.artifacts/f02/security"
  --disable-sandbox
  --configuration release
)
mkdir -p "$OUTPUT_ROOT/clang-module-cache"
CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" xcrun swift test "${COMMON[@]}"
GOCACHE="$ROOT/.artifacts/portable/go-cache" \
GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" test ./...

if [[ -f "$OUTPUT_ROOT/runtime/manifest.json" ]]; then
  "$OUTPUT_ROOT/bin/koala-f08" validate --artifact-dir "$OUTPUT_ROOT/runtime"
  if "$OUTPUT_ROOT/bin/koala-f08" profile-check \
    --artifact-dir "$OUTPUT_ROOT/runtime" --profile full --platform linux/arm64 \
    --catalog oci:ubuntu:24.04 >/dev/null 2>&1; then
    echo "unsupported full-profile pair was accepted" >&2
    exit 1
  fi
fi
