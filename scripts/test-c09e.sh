#!/bin/bash
# C09E: restart of a confirmed-failed persistent VM. State tests plus the real
# W05B2 crash sequence, whose validator now requires the restart.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c09e/evidence/$STAMP"
BUILD="${KOALA_C09E_BUILD:-$ROOT/.artifacts/w02c/build}"
mkdir -p "$EVIDENCE"; chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c09e/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c09e/swiftpm-module-cache"
for filter in KoalaLifecycleStateTests KoalaManagerTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
bash "$SCRIPT_DIR/test-w05b2.sh" >"$EVIDENCE/w05b2-crash-sequence.txt" 2>&1
RUN="$(tail -1 "$EVIDENCE/w05b2-crash-sequence.txt")"
cp "$RUN/case/share-lifecycle.json" "$EVIDENCE/share-lifecycle.json"
cp "$RUN/validator.stdout" "$EVIDENCE/w05b2-validator.stdout"
grep -q 'W05B2 validation passed' "$EVIDENCE/w05b2-validator.stdout"
grep -q '✔ Test confirmedFailedPersistentVMStartsAgainWithFreshAdmission() passed' \
  "$EVIDENCE/KoalaLifecycleStateTests.txt"
bash -n "$SCRIPT_DIR/test-c09e.sh"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
