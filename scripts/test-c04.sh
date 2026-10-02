#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c04/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c04/build"
RUNTIME="$(mktemp -d /tmp/koala-c04.XXXXXX)"
mkdir -p "$EVIDENCE/work" "$EVIDENCE/signing" "$RUNTIME/api"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c04/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c04/swiftpm-module-cache"

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$RUNTIME"
}
trap cleanup EXIT

CERT="$RUNTIME/cert.pem"
KEY="$RUNTIME/key.pem"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$KEY" -out "$CERT" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' \
  >"$EVIDENCE/openssl.stdout" 2>"$EVIDENCE/openssl.stderr"
CERT_SHA="$(openssl x509 -in "$CERT" -outform der | shasum -a 256 | awk '{print $1}')"
printf '%s\n' "$CERT_SHA" > "$EVIDENCE/certificate-sha256.txt"

REGISTRY_READY="$RUNTIME/registry.json"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" \
  --cert "$CERT" --key "$KEY" --ready "$REGISTRY_READY" \
  --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
PIDS+=("$REGISTRY_PID")
for _ in $(seq 1 250); do
  [[ -f "$REGISTRY_READY" ]] && break
  kill -0 "$REGISTRY_PID" 2>/dev/null || exit 1
  sleep 0.02
done
cp "$REGISTRY_READY" "$EVIDENCE/registry-metadata.json"
REGISTRY="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["registry"])' "$REGISTRY_READY")"

swift test --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-image-fixture --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-fixture.txt" 2>&1
swift build --product koala-image-extractor --scratch-path "$BUILD" \
  >"$EVIDENCE/swift-build-extractor.txt" 2>&1
BIN_DIR="$BUILD/arm64-apple-macosx/debug"
FIXTURE="$BIN_DIR/koala-image-fixture"
EXTRACTOR_APP="$RUNTIME/KoalaImageExtractor.app"
EXTRACTOR="$EXTRACTOR_APP/Contents/MacOS/koala-image-extractor"
mkdir -p "$EXTRACTOR_APP/Contents/MacOS"
cp "$BIN_DIR/koala-image-extractor" "$EXTRACTOR"
cat > "$EXTRACTOR_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>koala-image-extractor</string>
  <key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string>
  <key>CFBundleName</key><string>KoalaImageExtractor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
</dict></plist>
EOF
plutil -lint "$EXTRACTOR_APP/Contents/Info.plist" > "$EVIDENCE/signing/plutil.txt"
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor \
  --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" \
  "$EXTRACTOR_APP" >"$EVIDENCE/signing/codesign.stdout" 2>"$EVIDENCE/signing/codesign.stderr"
codesign --verify --deep --strict --verbose=2 "$EXTRACTOR_APP" \
  >"$EVIDENCE/signing/verify.stdout" 2>"$EVIDENCE/signing/verify.stderr"
codesign -d --entitlements :- "$EXTRACTOR" \
  >"$EVIDENCE/signing/entitlements.plist" 2>"$EVIDENCE/signing/entitlements.stderr"
codesign -dvv "$EXTRACTOR" >"$EVIDENCE/signing/details.stdout" \
  2>"$EVIDENCE/signing/details.txt"
shasum -a 256 "$EXTRACTOR" > "$EVIDENCE/signing/extractor-sha256.txt"

STATE="$EVIDENCE/work/state"
IMAGES="$EVIDENCE/work/images"
SOCKET="$RUNTIME/api/koala.sock"
READY="$RUNTIME/api.ready"
KEYCHAIN="$RUNTIME/fixture.keychain-db"
"$FIXTURE" serve "$STATE" "$IMAGES" "$SOCKET" "$(id -u)" 12 "$READY" \
  "$CERT_SHA" "$KEYCHAIN" "$EXTRACTOR" \
  >"$EVIDENCE/fixture.stdout" 2>"$EVIDENCE/fixture.stderr" &
FIXTURE_PID=$!
PIDS+=("$FIXTURE_PID")
for _ in $(seq 1 250); do
  [[ -f "$READY" ]] && break
  kill -0 "$FIXTURE_PID" 2>/dev/null || { cat "$EVIDENCE/fixture.stderr"; exit 1; }
  sleep 0.02
done

request() {
  local name="$1"; shift
  curl --silent --show-error --unix-socket "$SOCKET" \
    --dump-header "$EVIDENCE/$name.headers" --output "$EVIDENCE/$name.json" \
    --write-out '%{http_code}' "$@" > "$EVIDENCE/$name.status"
}

poll_operation() {
  local name="$1" operation="$2"
  for _ in $(seq 1 800); do
    request "$name" "http://localhost/v1/operations/$operation"
    state="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$EVIDENCE/$name.json")"
    [[ "$state" == succeeded || "$state" == failed || "$state" == cancelled ]] && return 0
    sleep 0.025
  done
  return 1
}

JSON=(-H 'Content-Type: application/json')
PREPARED_REF="$REGISTRY/prepared/demo:v1"
request prepared-pull-one "${JSON[@]}" -H 'Idempotency-Key: prepared-one' \
  --data "{\"reference\":\"$PREPARED_REF\"}" http://localhost/v1/images/pull &
CURL_ONE=$!
request prepared-pull-two "${JSON[@]}" -H 'Idempotency-Key: prepared-two' \
  --data "{\"reference\":\"$PREPARED_REF\"}" http://localhost/v1/images/pull &
CURL_TWO=$!
wait "$CURL_ONE"; wait "$CURL_TWO"
OP_ONE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/prepared-pull-one.json")"
OP_TWO="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/prepared-pull-two.json")"
poll_operation prepared-operation-one "$OP_ONE"
poll_operation prepared-operation-two "$OP_TWO"
if [[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$EVIDENCE/prepared-operation-one.json")" != succeeded ]]; then
  request prepared-diagnostic "${JSON[@]}" --data "{\"reference\":\"$PREPARED_REF\"}" \
    http://localhost/v1/test/images/pull-sync
  cat "$EVIDENCE/prepared-diagnostic.json" >&2
  exit 1
fi

for kind in traversal hardlink duplicate special diffid whiteout bomb trailing zstd; do
  request "$kind-pull" "${JSON[@]}" -H "Idempotency-Key: hostile-$kind" \
    --data "{\"reference\":\"$REGISTRY/$kind/demo:v1\"}" http://localhost/v1/images/pull
  operation="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/$kind-pull.json")"
  poll_operation "$kind-operation" "$operation"
done

ARTIFACT_DIGEST="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"]["prepared"]["artifactDigest"])' "$EVIDENCE/prepared-operation-one.json")"
ARTIFACT_HEX="${ARTIFACT_DIGEST#sha256:}"
ARTIFACT="$IMAGES/prepared/blobs/sha256/$ARTIFACT_HEX"
KEY_RECORD="$(find "$IMAGES/prepared/keys" -type f -name '*.json' -print -quit)"
cp "$KEY_RECORD" "$EVIDENCE/prepared-key-record.json"
stat -f '{"logicalBytes":%z,"allocatedBlocks":%b,"mode":"%Sp","uid":%u,"links":%l}' \
  "$ARTIFACT" > "$EVIDENCE/prepared-stat.json"
"$FIXTURE" export "$ARTIFACT" "$EVIDENCE/prepared-rootfs.tar" \
  >"$EVIDENCE/export.stdout" 2>"$EVIDENCE/export.stderr"

kill "$REGISTRY_PID"
wait "$REGISTRY_PID" 2>/dev/null || true
request offline-before-prune "${JSON[@]}" --data "{\"reference\":\"$PREPARED_REF\"}" \
  http://localhost/v1/test/images/resolve-offline

request prune-protected "${JSON[@]}" -H 'Idempotency-Key: prune-protected' \
  --data '{}' http://localhost/v1/images/prune
PRUNE_PROTECTED="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/prune-protected.json")"
poll_operation prune-protected-operation "$PRUNE_PROTECTED"

request rollback-add "${JSON[@]}" --data \
  "{\"artifactDigest\":\"$ARTIFACT_DIGEST\",\"ownerKind\":\"rollback\",\"ownerId\":\"rollback-1\"}" \
  http://localhost/v1/test/artifact-refs/add
for item in "$OP_ONE" "$OP_TWO"; do
  request "release-$item" "${JSON[@]}" --data \
    "{\"artifactDigest\":\"$ARTIFACT_DIGEST\",\"ownerKind\":\"operation\",\"ownerId\":\"$item\"}" \
    http://localhost/v1/test/artifact-refs/release
done
request prune-rollback "${JSON[@]}" -H 'Idempotency-Key: prune-rollback' \
  --data '{}' http://localhost/v1/images/prune
PRUNE_ROLLBACK="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/prune-rollback.json")"
poll_operation prune-rollback-operation "$PRUNE_ROLLBACK"

request rollback-release "${JSON[@]}" --data \
  "{\"artifactDigest\":\"$ARTIFACT_DIGEST\",\"ownerKind\":\"rollback\",\"ownerId\":\"rollback-1\"}" \
  http://localhost/v1/test/artifact-refs/release
request prune-unreferenced "${JSON[@]}" -H 'Idempotency-Key: prune-unreferenced' \
  --data '{}' http://localhost/v1/images/prune
PRUNE_UNREFERENCED="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/prune-unreferenced.json")"
poll_operation prune-unreferenced-operation "$PRUNE_UNREFERENCED"
request offline-after-prune "${JSON[@]}" --data "{\"reference\":\"$PREPARED_REF\"}" \
  http://localhost/v1/test/images/resolve-offline

python3 "$SCRIPT_DIR/validate_c04.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
kill "$FIXTURE_PID"
wait "$FIXTURE_PID" 2>/dev/null || true
sw_vers > "$EVIDENCE/sw-vers.txt"
xcodebuild -version > "$EVIDENCE/xcode-version.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name state.sqlite3-shm -print0 \
  | sort -z | xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
