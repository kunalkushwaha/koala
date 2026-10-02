#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c03/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c03/build"
RUNTIME="$(mktemp -d /tmp/koala-c03.XXXXXX)"
mkdir -p "$EVIDENCE/work" "$RUNTIME/api"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c03/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c03/swiftpm-module-cache"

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
python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$CERT" --key "$KEY" \
  --ready "$REGISTRY_READY" --audit "$EVIDENCE/registry-audit.jsonl" \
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
  >"$EVIDENCE/swift-build.txt" 2>&1
BIN="$BUILD/arm64-apple-macosx/debug/koala-image-fixture"
STATE="$EVIDENCE/work/state"
IMAGES="$EVIDENCE/work/images"
SOCKET="$RUNTIME/api/koala.sock"
READY="$RUNTIME/api.ready"
KEYCHAIN="$RUNTIME/fixture.keychain-db"
"$BIN" serve "$STATE" "$IMAGES" "$SOCKET" "$(id -u)" 8 "$READY" "$CERT_SHA" "$KEYCHAIN" \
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
  for _ in $(seq 1 400); do
    request "$name" "http://localhost/v1/operations/$operation"
    state="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$EVIDENCE/$name.json")"
    [[ "$state" == succeeded || "$state" == failed || "$state" == cancelled ]] && return 0
    sleep 0.025
  done
  return 1
}

JSON=(-H 'Content-Type: application/json')
request login-create "${JSON[@]}" -H 'Idempotency-Key: private-login' \
  --data "{\"registry\":\"$REGISTRY\",\"username\":\"developer\"}" \
  http://localhost/v1/registry-logins
UPLOAD_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["uploadId"])' "$EVIDENCE/login-create.json")"
LOGIN_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["registryId"])' "$EVIDENCE/login-create.json")"
request login-replay "${JSON[@]}" -H 'Idempotency-Key: private-login' \
  --data "{\"registry\":\"$REGISTRY\",\"username\":\"developer\"}" \
  http://localhost/v1/registry-logins
request upload -X PUT -H 'Content-Type: application/octet-stream' \
  --data-binary 'c03-super-secret' "http://localhost/v1/credential-uploads/$UPLOAD_ID"
request upload-status "http://localhost/v1/credential-uploads/$UPLOAD_ID"
request upload-duplicate -X PUT -H 'Content-Type: application/octet-stream' \
  --data-binary 'different' "http://localhost/v1/credential-uploads/$UPLOAD_ID"

PRIVATE_REF="$REGISTRY/private/demo:v1"
request private-pull "${JSON[@]}" -H 'Idempotency-Key: private-pull' \
  --data "{\"reference\":\"$PRIVATE_REF\",\"registryLoginId\":\"$LOGIN_ID\"}" \
  http://localhost/v1/images/pull
PRIVATE_OP="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/private-pull.json")"
poll_operation private-operation "$PRIVATE_OP"
request logout -X DELETE "http://localhost/v1/registry-logins/$LOGIN_ID"

PUBLIC_REF="$REGISTRY/public/demo:v1"
request public-pull-one "${JSON[@]}" -H 'Idempotency-Key: public-one' \
  --data "{\"reference\":\"$PUBLIC_REF\"}" http://localhost/v1/images/pull &
CURL_ONE=$!
request public-pull-two "${JSON[@]}" -H 'Idempotency-Key: public-two' \
  --data "{\"reference\":\"$PUBLIC_REF\"}" http://localhost/v1/images/pull &
CURL_TWO=$!
wait "$CURL_ONE"; wait "$CURL_TWO"
PUBLIC_OP_ONE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/public-pull-one.json")"
PUBLIC_OP_TWO="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/public-pull-two.json")"
poll_operation public-operation-one "$PUBLIC_OP_ONE"
poll_operation public-operation-two "$PUBLIC_OP_TWO"

for kind in unsupported malformed mismatch truncated; do
  request "$kind-pull" "${JSON[@]}" -H "Idempotency-Key: $kind" \
    --data "{\"reference\":\"$REGISTRY/$kind/demo:v1\"}" http://localhost/v1/images/pull
  operation="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/$kind-pull.json")"
  poll_operation "$kind-operation" "$operation"
done

kill "$REGISTRY_PID"
wait "$REGISTRY_PID" 2>/dev/null || true
request offline "${JSON[@]}" --data "{\"reference\":\"$PUBLIC_REF\"}" \
  http://localhost/v1/test/images/resolve-offline
request images http://localhost/v1/images

python3 "$SCRIPT_DIR/validate_c03.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
sw_vers > "$EVIDENCE/sw-vers.txt"
xcodebuild -version > "$EVIDENCE/xcode-version.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
