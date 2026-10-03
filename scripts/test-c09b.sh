#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c09b/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c09b/build"
mkdir -p "$EVIDENCE/bin" "$EVIDENCE/state"
chmod 700 "$EVIDENCE" "$EVIDENCE/state"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c09b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c09b/swiftpm-module-cache"

cmp "$ROOT/docs/contracts/state.sql" \
  "$ROOT/Sources/KoalaCore/Resources/state-v1.sql"
swift test --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-manager-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
cp "$BUILD/arm64-apple-macosx/debug/koala-manager-fixture" \
  "$EVIDENCE/bin/koala-manager-fixture"

"$EVIDENCE/bin/koala-manager-fixture" suite "$EVIDENCE/state" \
  >"$EVIDENCE/suite-report.json" 2>"$EVIDENCE/suite.stderr"
sqlite3 "$EVIDENCE/state/state.sqlite3" ".schema" >"$EVIDENCE/sqlite-schema.txt"
sqlite3 -json "$EVIDENCE/state/state.sqlite3" \
  "select id,observed_state from vms order by id" >"$EVIDENCE/sqlite-vms.json"
sqlite3 -json "$EVIDENCE/state/state.sqlite3" \
  "select id,kind,state,checkpoint from operations order by id" \
  >"$EVIDENCE/sqlite-operations.json"

python3 "$SCRIPT_DIR/validate_c09b.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
shasum -a 256 "$EVIDENCE/bin/koala-manager-fixture" \
  >"$EVIDENCE/fixture-sha256.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
