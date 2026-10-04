#!/bin/bash
# W08A2: crash producers and the audit projector at every spool commit point,
# recover, and check exactly-once results independently (validate_w08a2.py).
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w08a2/evidence/$STAMP"
BUILD="${KOALA_W08A2_BUILD:-$ROOT/.artifacts/w02c/build}"
mkdir -p "$EVIDENCE/producer"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w08a2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w08a2/swiftpm-module-cache"

swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-log-spool-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
FIXTURE="$BUILD/arm64-apple-macosx/release/koala-log-spool-fixture"

for point in afterSegmentReserve afterRotationReserve afterSegmentCreate afterRecordWrite \
             afterFsync afterCommit; do
  dir="$EVIDENCE/producer/$point"
  "$FIXTURE" producer-prepare "$dir"
  set +e
  "$FIXTURE" producer-crash "$dir" "$point" 2>"$dir/crash.stderr"
  echo $? >"$dir/crash.exit"
  set -e
  "$FIXTURE" producer-recover "$dir" "$dir/out.json"
done

PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/validate_w08a2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w08a2.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w08a2/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w08a2.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
