#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c09a/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c09a/build"
mkdir -p "$EVIDENCE/bin" "$EVIDENCE/state"
chmod 700 "$EVIDENCE" "$EVIDENCE/state"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c09a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c09a/swiftpm-module-cache"

cmp "$ROOT/docs/contracts/state.sql" \
  "$ROOT/Sources/KoalaCore/Resources/state-v1.sql"
swift test --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-lifecycle-state-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
cp "$BUILD/arm64-apple-macosx/debug/koala-lifecycle-state-fixture" \
  "$EVIDENCE/bin/koala-lifecycle-state-fixture"

"$EVIDENCE/bin/koala-lifecycle-state-fixture" suite "$EVIDENCE/state" \
  >"$EVIDENCE/suite-report.json" 2>"$EVIDENCE/suite.stderr"
sqlite3 "$EVIDENCE/state/state.sqlite3" ".schema" >"$EVIDENCE/sqlite-schema.txt"
sqlite3 -json "$EVIDENCE/state/state.sqlite3" \
  "select id,mode,current_spec_generation,observed_state,cleanup_policy,deleted_at from vms order by created_at,id" \
  >"$EVIDENCE/sqlite-vms.json"
sqlite3 -json "$EVIDENCE/state/state.sqlite3" \
  "select id,kind,state,checkpoint,error_code from operations order by created_at,id" \
  >"$EVIDENCE/sqlite-operations.json"

python3 "$SCRIPT_DIR/validate_c09a.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
shasum -a 256 "$EVIDENCE/bin/koala-lifecycle-state-fixture" \
  >"$EVIDENCE/fixture-sha256.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
