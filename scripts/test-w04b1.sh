#!/bin/bash
# W04B1: SafeHostTransfer on real APFS directories, plus the agent regression.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w04b1/evidence/$STAMP"
BUILD="${KOALA_W04B1_BUILD:-$ROOT/.artifacts/w02c/build}"
mkdir -p "$EVIDENCE"; chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w04b1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w04b1/swiftpm-module-cache"

for filter in SafeHostTransferTests KoalaTransferTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
# Helper reaping once hung a cooperative thread: repeat under an alarm.
for run in $(seq 10); do
  perl -e 'alarm 180; exec @ARGV' swift test --skip-build --disable-sandbox \
    --scratch-path "$BUILD" --filter SafeHostTransferTests 2>&1 | grep -E 'Test run with' \
    >>"$EVIDENCE/repeat-runs.txt"
done
# The agent changed (parent identity recheck): rerun its full adversarial suite.
"$SCRIPT_DIR/test-w04a2a.sh" >"$EVIDENCE/w04a2a-regression.txt" 2>&1
python3 "$SCRIPT_DIR/validate_w04b1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w04b1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w04b1/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w04b1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
