#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARTIFACT_DIR="${1:-$ROOT/.artifacts/f02/runtime}"
DOWNLOAD_DIR="$ROOT/.artifacts/f02/downloads"
KERNEL="${KOALA_F02_KERNEL:-$DOWNLOAD_DIR/vmlinux.container}"
KATA_URL="https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz"

if [ ! -f "$KERNEL" ]; then
  mkdir -p "$DOWNLOAD_DIR/unpack"
  ARCHIVE="$DOWNLOAD_DIR/kata-static-3.17.0-arm64.tar.xz"
  if [ ! -f "$ARCHIVE" ]; then
    curl --fail --silent --show-error --location "$KATA_URL" --output "$ARCHIVE"
  fi
  tar -xJf "$ARCHIVE" -C "$DOWNLOAD_DIR/unpack"
  cp -L "$DOWNLOAD_DIR/unpack/opt/kata/share/kata-containers/vmlinux.container" "$KERNEL"
fi

F02_BIN="$($ROOT/scripts/build-f02.sh)"
"$F02_BIN" prepare --artifact-dir "$ARTIFACT_DIR" --kernel "$KERNEL"
