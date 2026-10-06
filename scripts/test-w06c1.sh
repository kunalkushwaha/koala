#!/bin/bash
# W06C1: real-Keychain secret isolation on real lean and full guests:
# registry separation, guest-root abuse, replace/delete and residual scans.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w06c1/evidence/$STAMP"
BUILD="${KOALA_W06C1_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w06c1/r/${TOKEN:0:8}"
mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w06c1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w06c1/swiftpm-module-cache"
RUNTIME_ROOT=""
cleanup() {
  pkill -f -- "--run-dir /tmp/koala-w06b-" >/dev/null 2>&1 || true
  docker rm -f "koala-w06c1-extract-${TOKEN:0:8}" >/dev/null 2>&1 || true
  if [[ -n "$RUNTIME_ROOT" && "$RUNTIME_ROOT" == /tmp/koala-w06b-* ]]; then rm -rf "$RUNTIME_ROOT"; fi
}
trap cleanup EXIT INT TERM

# The suite boots guests (W06C1 shares the fixture): current helpers and image.
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w06c1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker create --name "koala-w06c1-extract-${TOKEN:0:8}" koala-w06c1-guest-builder >/dev/null
docker cp "koala-w06c1-extract-${TOKEN:0:8}:/koala-exec-status" "$STAGING/koala-exec-status"
docker cp "koala-w06c1-extract-${TOKEN:0:8}:/koala-transfer" "$STAGING/koala-transfer"
docker rm -f "koala-w06c1-extract-${TOKEN:0:8}" >/dev/null

for filter in KoalaSecretsTests KoalaImageTests KoalaManagerTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-secret-delivery-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
BIN="$STAGING/koala-secret-delivery-fixture"
cp "$BUILD/arm64-apple-macosx/release/koala-secret-delivery-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.secret-delivery-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --strict --verbose=4 "$BIN" 2>"$EVIDENCE/codesign-verify.txt"

# Canaries live outside the evidence tree, which is scanned for them.
printf '{"db-token":"w06c1-db-%s","api-key":"w06c1-api-%s","registry":"w06c1-reg-%s","db-token-replaced":"w06c1-new-%s"}' \
  "$(uuidgen)" "$(uuidgen)" "$(uuidgen)" "$(uuidgen)" >"$STAGING/canaries.json"
"$BIN" isolation "$EVIDENCE/isolation" "$F02" "$F08" "$STAGING/koala-exec-status" "$STAGING/koala-transfer" \
  "$STAGING/canaries.json" 2>&1 | tee "$EVIDENCE/suite.stdout"
RUNTIME_ROOT="$(cat "$EVIDENCE/isolation/runtime-root.txt")"
python3 "$SCRIPT_DIR/validate_w06c1.py" "$EVIDENCE" "$RUNTIME_ROOT" "$STAGING/canaries.json" \
  | tee "$EVIDENCE/validator.stdout"
cleanup
# Guest disk images were scanned above (image-scan.json); they are large and
# guest-controlled, so they are not retained. The temporary Keychain is removed.
find "$EVIDENCE/isolation" -path '*/scratch/*' \( -name 'writable.ext4' -o -name 'root.ext4' \) -delete
rm -f "$EVIDENCE/isolation/isolation.keychain-db"

# The fixture's shared suite (W06B1/W06B2 cases) and W06A, C03, W01C.
"$SCRIPT_DIR/test-w06b1.sh" >"$EVIDENCE/w06b1-regression.txt" 2>&1
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w06c1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w06c1/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w06c1.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
