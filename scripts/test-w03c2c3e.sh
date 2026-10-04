#!/bin/bash
# W03C2C3E: disposable-job cleanup retains host shares, link targets, volumes and evidence.
set -euo pipefail
umask 077

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SHORT="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w03c2c3e/evidence/$STAMP"
BUILD="${KOALA_W03C2C3E_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w03c2c3e/r/$SHORT"
BIN="$STAGING/koala-job-volume-success-fixture"
TOOLS="${KOALA_W03C2C3B_RUNTIME_TOOLS:-$ROOT/.artifacts/w03c2c3b/r/75d14ba7}"
SUITE_RUNTIME="/tmp/koala-c3es-$SHORT"
PROBE_RUNTIME="/tmp/koala-c3ep-$SHORT"

mkdir -p "$EVIDENCE/bin" "$STAGING" "$SUITE_RUNTIME" "$PROBE_RUNTIME"
chmod 700 "$EVIDENCE" "$EVIDENCE/bin" "$STAGING" "$SUITE_RUNTIME" "$PROBE_RUNTIME"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w03c2c3e/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w03c2c3e/swiftpm-module-cache"

cleanup() {
  pkill -f -- "--run-dir $SUITE_RUNTIME/" 2>/dev/null || true
  pkill -f -- "--run-dir $PROBE_RUNTIME/" 2>/dev/null || true
  rm -rf "$SUITE_RUNTIME" "$PROBE_RUNTIME"
}
trap cleanup EXIT INT TERM

cp "$TOOLS/busybox" "$STAGING/busybox"
cp "$TOOLS/koala-exec-status" "$STAGING/koala-exec-status"
chmod 700 "$STAGING/busybox" "$STAGING/koala-exec-status"

for filter in KoalaJobsTests KoalaRuntimeTests KoalaStorageTests KoalaWorkerTests; do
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

# Successful and timed-out disposable jobs with RO/RW shares, a volume and hostile links.
"$BIN" share-retention "$EVIDENCE/case" "$F02" "$F08" "$STAGING/busybox" \
  "$STAGING/koala-exec-status" "$BIN" "$SUITE_RUNTIME" \
  >"$EVIDENCE/share-retention.stdout" 2>"$EVIDENCE/share-retention.stderr"
DATABASE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["stateDatabasePath"])' "$EVIDENCE/case/share-retention.json")"
sqlite3 "$DATABASE" ".backup '$EVIDENCE/final-state.sqlite3'"
mkdir -p "$EVIDENCE/runs"
for directory in "$SUITE_RUNTIME"/*/; do
  run="$(basename "$directory")"; mkdir -p "$EVIDENCE/runs/$run"
  for name in events.jsonl serial.log sandbox.sb plan.json; do
    if test -f "$directory/$name"; then cp "$directory/$name" "$EVIDENCE/runs/$run/"; fi
  done
done
for name in success timeout; do
  volume="$(python3 -c 'import json,sys; print([c for c in json.load(open(sys.argv[1]))["cases"] if c["name"]==sys.argv[2]][0]["volumePath"])' "$EVIDENCE/case/share-retention.json" "$name")"
  "$BIN" inspect-volume "$volume" /marker.txt >"$EVIDENCE/volume-$name.txt"
done
sleep 2
ps -axo pid,ppid,state,command >"$EVIDENCE/processes-final.txt"
if grep -q -- "$SUITE_RUNTIME" "$EVIDENCE/processes-final.txt"; then
  echo "worker survived" >&2; exit 1
fi
python3 "$SCRIPT_DIR/validate_w03c2c3e.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
python3 "$SCRIPT_DIR/validate_w05b2.py" \
  "${KOALA_W05B2_EVIDENCE:-$ROOT/.artifacts/w05b2/evidence/20261004T084818Z-c433d620-8d3d-46ca-81a6-a74d9cf2f1b2}" \
  | tee "$EVIDENCE/w05b2-validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w03c2c3e.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w03c2c3e/pycache" \
  python3 -m py_compile "$SCRIPT_DIR/validate_w03c2c3e.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt" 2>&1
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.ext4' ! -path '*/blobs/*' \
  ! -name '*.sqlite3*' -print0 | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
cleanup
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
