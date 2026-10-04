#!/bin/bash
# W04B2A: commit settlement — agent intent record and `recover`, worker
# reconcile, manager restart recovery with a killed manager process.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w04b2a/evidence/$STAMP"
BUILD="${KOALA_W04B2A_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w04b2a/r/${TOKEN:0:8}"
mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w04b2a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w04b2a/swiftpm-module-cache"

SOURCE="$ROOT/Experiments/F08/Guest/koala-transfer.c"
cc -O2 -Wall -Wextra -Werror -o "$STAGING/koala-transfer-host" "$SOURCE"
cc -O2 -Wall -Wextra -Werror -DKOALA_TRANSFER_FAULTS -o "$STAGING/koala-transfer-host-faults" "$SOURCE"

for filter in WorkerTransferTests KoalaTransferTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-guest-transfer-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
BIN="$STAGING/koala-guest-transfer-fixture"
cp "$BUILD/arm64-apple-macosx/release/koala-guest-transfer-fixture" "$BIN"
chmod 700 "$BIN"
"$BIN" restart "$EVIDENCE/restart" "$STAGING/koala-transfer-host" "$STAGING/koala-transfer-host-faults" \
  2>&1 | tee "$EVIDENCE/restart.stdout"
for name in restart-before-publish restart-after-prepare restart-after-publish restart-after-record; do
  sqlite3 "$EVIDENCE/restart/$name/state/state.sqlite3" ".backup '$EVIDENCE/$name.sqlite3'"
done

# The agent and the worker's settlement changed: rerun their suites, the
# real-VM relay proof and the client stream proof.
"$SCRIPT_DIR/test-w04a2a.sh" >"$EVIDENCE/w04a2a-regression.txt" 2>&1
"$SCRIPT_DIR/test-w04a2b1.sh" >"$EVIDENCE/w04a2b1-regression.txt" 2>&1
"$SCRIPT_DIR/test-w04a2b2.sh" >"$EVIDENCE/w04a2b2-regression.txt" 2>&1

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/validate_w04b2a.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w04b2a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w04b2a/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w04b2a.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
