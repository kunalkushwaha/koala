#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c10b/evidence/$STAMP"
BUILD="${KOALA_C10B_BUILD:-$ROOT/.artifacts/c09c/build}"
mkdir -p "$ROOT/.artifacts/c10b/evidence"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c10b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c10b/swiftpm-module-cache"

swift test --disable-sandbox --scratch-path "$BUILD" \
  --filter KoalaRuntimeUpdateTests 2>&1 | tee "$ROOT/.artifacts/c10b/focused-tests.txt"
swift build --disable-sandbox --scratch-path "$BUILD" -c release \
  --product koala-runtime-update-fixture 2>&1 | tee "$ROOT/.artifacts/c10b/release-build.txt"
BIN="$BUILD/arm64-apple-macosx/release/koala-runtime-update-fixture"
"$BIN" --root "$EVIDENCE" | tee "$ROOT/.artifacts/c10b/fixture-report.txt"
for STAGE in accept commit; do
  for PHASE in before after; do
    TRANSACTION="$EVIDENCE/transaction-$STAGE-$PHASE"
    "$BIN" --prepare-transaction "$TRANSACTION" "$STAGE"
    set +e
    "$BIN" --crash-transaction "$TRANSACTION" "$STAGE" "$PHASE"
    STATUS=$?
    set -e
    python3 "$SCRIPT_DIR/snapshot_c10b_transaction.py" \
      "$TRANSACTION" "$STAGE" "$PHASE" "$STATUS" \
      "$TRANSACTION/crash-snapshot.json"
    "$BIN" --recover-transaction "$TRANSACTION" \
      >"$TRANSACTION/recovery-report.json"
  done
done
cp "$ROOT/.artifacts/c10b/focused-tests.txt" "$EVIDENCE/focused-tests.txt"
cp "$ROOT/.artifacts/c10b/release-build.txt" "$EVIDENCE/release-build.txt"
python3 "$SCRIPT_DIR/validate_c10b.py" "$EVIDENCE" "$ROOT" \
  | tee "$EVIDENCE/validator.stdout"
sqlite3 "$EVIDENCE/state/state.sqlite3" \
  "pragma integrity_check; pragma foreign_key_check;" >"$EVIDENCE/sqlite-check.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
