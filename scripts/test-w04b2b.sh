#!/bin/bash
# W04B2B: real lean and full copies through SafeHostTransfer, the WebSocket
# API in a manager process, the worker relay and the guest agent.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w04b2b/evidence/$STAMP"
BUILD="${KOALA_W04B2B_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w04b2b/r/${TOKEN:0:8}"
CONTAINER="koala-w04b2b-extract-${TOKEN:0:8}"
mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w04b2b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w04b2b/swiftpm-module-cache"
cleanup() { docker rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM

# The full image ships koala-transfer built from the current source.
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w04b2b-guest-builder "$ROOT/Experiments/F08/Guest" \
  >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker create --name "$CONTAINER" koala-w04b2b-guest-builder >/dev/null
docker cp "$CONTAINER:/koala-exec-status" "$STAGING/koala-exec-status"
docker cp "$CONTAINER:/koala-transfer" "$STAGING/koala-transfer"
cleanup
file "$STAGING/koala-exec-status" "$STAGING/koala-transfer" >"$EVIDENCE/guest-helper-file.txt"
shasum -a 256 "$STAGING/koala-transfer" "$ROOT/Experiments/F08/Guest/koala-transfer.c" \
  >"$EVIDENCE/agent-sha256.txt"
cc -O2 -Wall -Wextra -Werror -o "$STAGING/koala-transfer-host" "$ROOT/Experiments/F08/Guest/koala-transfer.c"

for filter in KoalaTransferTests WorkerTransferTests; do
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

"$BIN" copy "$EVIDENCE/copy" "$F02" "$F08" "$STAGING/koala-exec-status" "$STAGING/koala-transfer" \
  "$STAGING/koala-transfer-host" 2>&1 | tee "$EVIDENCE/copy.stdout"
for profile in lean full; do
  sqlite3 "$EVIDENCE/copy/$profile/state/state.sqlite3" ".backup '$EVIDENCE/$profile-state.sqlite3'"
done

# The agent changed (cleanup when the host channel is lost): rerun its suite.
"$SCRIPT_DIR/test-w04a2a.sh" >"$EVIDENCE/w04a2a-regression.txt" 2>&1
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/validate_w04b2b.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w04b2b.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w04b2b/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w04b2b.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
