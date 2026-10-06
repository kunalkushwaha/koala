#!/bin/bash
# W04A2B1: worker transfer relay and manager channel, host processes and a real lean guest.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w04a2b1/evidence/$STAMP"
BUILD="${KOALA_W04A2B1_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w04a2b1/r/${TOKEN:0:8}"
CONTAINER="koala-w04a2b1-extract-${TOKEN:0:8}"
mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w04a2b1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w04a2b1/swiftpm-module-cache"
cleanup() { docker rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM

# Guest helpers from the image builder stage (the same stage the full image copies from).
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w04a2b1-guest-builder "$ROOT/Experiments/F08/Guest" \
  >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker create --name "$CONTAINER" koala-w04a2b1-guest-builder >/dev/null
docker cp "$CONTAINER:/koala-exec-status" "$STAGING/koala-exec-status"
docker cp "$CONTAINER:/koala-transfer" "$STAGING/koala-transfer"
cleanup
file "$STAGING/koala-exec-status" "$STAGING/koala-transfer" >"$EVIDENCE/guest-helper-file.txt"
shasum -a 256 "$STAGING/koala-exec-status" "$STAGING/koala-transfer" >"$EVIDENCE/guest-helper-sha256.txt"

# Host agents for the relay fault cases.
cc -O2 -Wall -Wextra -Werror -o "$STAGING/koala-transfer-host" "$ROOT/Experiments/F08/Guest/koala-transfer.c"
cc -O2 -Wall -Wextra -Werror -DKOALA_TRANSFER_FAULTS -o "$STAGING/koala-transfer-host-faults" \
  "$ROOT/Experiments/F08/Guest/koala-transfer.c"

for filter in WorkerTransferTests KoalaTransferTests KoalaWorkerTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-guest-transfer-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
BIN="$STAGING/koala-guest-transfer-fixture"
cp "$BUILD/arm64-apple-macosx/release/koala-guest-transfer-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.guest-transfer-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --strict --verbose=4 "$BIN" 2>"$EVIDENCE/codesign-verify.txt"

"$BIN" host "$EVIDENCE/host" "$STAGING/koala-transfer-host" "$STAGING/koala-transfer-host-faults" \
  2>&1 | tee "$EVIDENCE/host.stdout"
"$BIN" lean "$EVIDENCE/guest" "$F02" "$STAGING/koala-exec-status" "$STAGING/koala-transfer" \
  2>&1 | tee "$EVIDENCE/lean.stdout"
for state in "$EVIDENCE"/host/*/state/state.sqlite3 "$EVIDENCE/guest/lean/state/state.sqlite3"; do
  sqlite3 "$state" ".backup '$state.copy'"
done
python3 "$SCRIPT_DIR/validate_w04a2b1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"

"$SCRIPT_DIR/test-w02c.sh" >"$EVIDENCE/w02c-regression.txt" 2>&1
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w04a2b1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w04a2b1/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w04a2b1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
