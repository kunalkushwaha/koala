#!/bin/bash
# W08A1: crash the log spool at every fault point, recover it, flood it, and
# reconcile segment files and SQLite independently (validate_w08a1.py).
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w08a1/evidence/$STAMP"
BUILD="${KOALA_W08A1_BUILD:-$ROOT/.artifacts/w02c/build}"
mkdir -p "$EVIDENCE/crash"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w08a1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w08a1/swiftpm-module-cache"

swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-log-spool-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
FIXTURE="$BUILD/arm64-apple-macosx/release/koala-log-spool-fixture"

for point in afterSegmentReserve afterRotationReserve afterSegmentCreate afterRecordWrite \
             afterFsync afterCommit afterEvictionCommit afterUnlink; do
  dir="$EVIDENCE/crash/$point"
  "$FIXTURE" prepare "$dir"
  set +e
  "$FIXTURE" crash "$dir" "$point" 2>"$dir/crash.stderr"
  echo $? >"$dir/crash.exit"
  set -e
  "$FIXTURE" recover "$dir" "$dir/recover.json"
done

CANARY="HOST_SECRET=Canary-$(uuidgen)"
printf '%s\n' "$CANARY" >"$EVIDENCE/host-canary.txt"
"$FIXTURE" flood "$EVIDENCE/flood" "$EVIDENCE/flood.json" "$CANARY"

python3 "$SCRIPT_DIR/validate_w08a1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w08a1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w08a1/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w08a1.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
