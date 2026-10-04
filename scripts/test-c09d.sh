#!/bin/bash
# C09D: per-run scratch is removed after confirmed termination and reconciled at recovery.
set -euo pipefail
umask 077

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SHORT="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c09d/evidence/$STAMP"
BUILD="${KOALA_C09D_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/c09d/r/$SHORT"
BIN="$STAGING/koala-job-volume-success-fixture"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
SUITE_RUNTIME="/tmp/koala-c9ds-$SHORT"
PROBE_RUNTIME="/tmp/koala-c9dp-$SHORT"

mkdir -p "$EVIDENCE/bin" "$STAGING" "$SUITE_RUNTIME" "$PROBE_RUNTIME"
chmod 700 "$EVIDENCE" "$EVIDENCE/bin" "$STAGING" "$SUITE_RUNTIME" "$PROBE_RUNTIME"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c09d/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c09d/swiftpm-module-cache"

cleanup() {
  pkill -f -- "--run-dir $SUITE_RUNTIME/" 2>/dev/null || true
  pkill -f -- "--run-dir $PROBE_RUNTIME/" 2>/dev/null || true
  rm -rf "$SUITE_RUNTIME" "$PROBE_RUNTIME"
}
trap cleanup EXIT INT TERM

cp "$TOOLS/busybox" "$STAGING/busybox"
cp "$TOOLS/koala-exec-status" "$STAGING/koala-exec-status"
chmod 700 "$STAGING/busybox" "$STAGING/koala-exec-status"

for filter in scratchRemover confirmedTerminationReleases KoalaRuntimeTests KoalaManagerTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-volume-success-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
cp "$BUILD/arm64-apple-macosx/release/koala-job-volume-success-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --deep --strict --verbose=4 "$BIN" 2>"$EVIDENCE/codesign-verify.txt"
codesign -d --entitlements :- "$BIN" >"$EVIDENCE/entitlements.plist" \
  2>"$EVIDENCE/codesign-display.txt"
cp "$BIN" "$EVIDENCE/bin/koala-job-volume-success-fixture"

# Leftover reconciliation, live-run retention and removal after termination.
"$BIN" scratch-reconcile "$EVIDENCE/case" "$F02" "$F08" "$STAGING/busybox" \
  "$STAGING/koala-exec-status" "$BIN" "$SUITE_RUNTIME" \
  >"$EVIDENCE/scratch-reconcile.stdout" 2>"$EVIDENCE/scratch-reconcile.stderr"
# Real lean and full jobs leave no scratch once they finish.
"$BIN" suite "$EVIDENCE/suite" "$F02" "$F08" "$STAGING/busybox" \
  "$STAGING/koala-exec-status" "$BIN" "$PROBE_RUNTIME" \
  >"$EVIDENCE/suite-report.json" 2>"$EVIDENCE/suite.stderr"
sleep 2
ps -axo pid,ppid,state,command >"$EVIDENCE/processes-final.txt"
if grep -q -- "$SUITE_RUNTIME\|$PROBE_RUNTIME" "$EVIDENCE/processes-final.txt"; then
  echo "worker survived" >&2; exit 1
fi
python3 "$SCRIPT_DIR/validate_c09d.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
# Earlier deadline and disruption cases with the changed worker and helper.


swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-c09d.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/c09d/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_c09d.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt" 2>&1
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.ext4' ! -path '*/blobs/*' \
  ! -name '*.sqlite3*' -print0 | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
