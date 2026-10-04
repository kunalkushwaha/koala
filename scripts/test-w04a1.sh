#!/bin/bash
# W04A1: transfer contract, v7 ledger, codec and manager service.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w04a1/evidence/$STAMP"
BUILD="${KOALA_W04A1_BUILD:-$ROOT/.artifacts/w02c/build}"
mkdir -p "$EVIDENCE"; chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w04a1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w04a1/swiftpm-module-cache"
for filter in KoalaTransferTests KoalaCoreTests KoalaAPITests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-transfer-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-transfer-fixture" "$EVIDENCE/case" \
  >"$EVIDENCE/fixture.stdout" 2>"$EVIDENCE/fixture.stderr"
sqlite3 "$EVIDENCE/case/state/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'"
python3 "$SCRIPT_DIR/validate_w04a1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w04a1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w04a1/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w04a1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
