#!/bin/bash
# W05A1: durable share grants and boot revalidation on real APFS directories.
set -euo pipefail
umask 077

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w05a1/evidence/$STAMP"
BUILD="${KOALA_W05A1_BUILD:-$ROOT/.artifacts/w02c/build}"
CASE="$EVIDENCE/case"
mkdir -p "$EVIDENCE" "$CASE"
chmod 700 "$EVIDENCE" "$CASE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w05a1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w05a1/swiftpm-module-cache"

for filter in ShareGrantTests KoalaCoreTests KoalaManagerTests KoalaJobsTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-share-grant-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
"$BUILD/arm64-apple-macosx/release/koala-share-grant-fixture" "$CASE" \
  >"$EVIDENCE/report.json" 2>"$EVIDENCE/fixture.stderr"
DATABASE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["stateDatabase"])' "$EVIDENCE/report.json")"
sqlite3 "$DATABASE" ".backup '$EVIDENCE/state.sqlite3'"
find "$CASE/host" -maxdepth 1 -exec stat -f '%N %d %i %Lp %Su %HT' {} \; | sort \
  >"$EVIDENCE/host-identities.txt"
python3 "$SCRIPT_DIR/validate_w05a1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w05a1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w05a1/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w05a1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt" 2>&1
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -path "*/case/*" -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
