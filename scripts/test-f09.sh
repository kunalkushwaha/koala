#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F09_OUT:-$ROOT/.artifacts/f09}"
RUNTIME="${KOALA_F02_RUNTIME:-$ROOT/.artifacts/f02/runtime}"
"$ROOT/scripts/build-f09.sh" >/dev/null

STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$OUTPUT_ROOT/evidence/$STAMP"
mkdir -p "$EVIDENCE"
chmod 700 "$EVIDENCE"
KEYCHAIN="$EVIDENCE/f09-fixture.keychain-db"
KEYCHAIN_PASSWORD="f09-$(uuidgen)"
KEYCHAIN_SERVICE="dev.koala.f09.fixture.$STAMP"
KEYCHAIN_ACCOUNT="fixture"
KEYCHAIN_SENTINEL="sentinel-$(uuidgen)"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security add-generic-password -A -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" \
  -w "$KEYCHAIN_SENTINEL" "$KEYCHAIN"
security find-identity -v -p codesigning > "$EVIDENCE/code-signing-identities.txt" || true
sw_vers > "$EVIDENCE/sw-vers.txt"
xcodebuild -version > "$EVIDENCE/xcode-version.txt"
cp "$OUTPUT_ROOT/binary-sha256.txt" "$EVIDENCE/binary-sha256.txt"
cp -R "$OUTPUT_ROOT/signing" "$EVIDENCE/signing"

"$OUTPUT_ROOT/bin/koala-f09-manager" run \
  --artifact-dir "$RUNTIME" \
  --evidence-dir "$EVIDENCE" \
  --worker "$OUTPUT_ROOT/helpers/KoalaF09WorkerSeatbelt.app/Contents/MacOS/KoalaF09WorkerSeatbelt" \
  --network-probe "$OUTPUT_ROOT/helpers/KoalaF09NetworkProbe.app/Contents/MacOS/KoalaF09NetworkProbe" \
  --extractor "$OUTPUT_ROOT/helpers/KoalaF09Image.app/Contents/MacOS/KoalaF09Image" \
  --network-helper "$OUTPUT_ROOT/helpers/KoalaNetF09.app/Contents/MacOS/KoalaNetF09" \
  --keychain "$KEYCHAIN" \
  --keychain-service "$KEYCHAIN_SERVICE" \
  --keychain-account "$KEYCHAIN_ACCOUNT" \
  > "$EVIDENCE/stdout.json" \
  2> "$EVIDENCE/stderr.log"

python3 "$ROOT/scripts/validate_f09.py" "$EVIDENCE"
printf '%s\n' "$EVIDENCE"
