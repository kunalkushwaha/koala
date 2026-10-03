#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c01/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c01/build"
mkdir -p "$EVIDENCE"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c01/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c01/swiftpm-module-cache"

cmp "$ROOT/docs/contracts/state.sql" \
  "$ROOT/Sources/KoalaCore/Resources/state-v1.sql"
swift test --scratch-path "$BUILD" --no-parallel 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-state-fixture --scratch-path "$BUILD" \
  > "$EVIDENCE/swift-build.txt" 2>&1
BIN="$BUILD/arm64-apple-macosx/debug/koala-state-fixture"
"$BIN" suite "$EVIDENCE" > "$EVIDENCE/suite.stdout" 2> "$EVIDENCE/suite.stderr"
python3 "$SCRIPT_DIR/validate_c01.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"

sw_vers > "$EVIDENCE/sw-vers.txt"
xcodebuild -version > "$EVIDENCE/xcode-version.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
python3 -c 'import sqlite3; print(sqlite3.sqlite_version)' > "$EVIDENCE/python-sqlite-version.txt"
shasum -a 256 "$ROOT/docs/contracts/state.sql" \
  "$ROOT/Sources/KoalaCore/Resources/state-v1.sql" > "$EVIDENCE/schema-sha256.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
