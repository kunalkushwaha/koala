#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w06a/evidence/$STAMP"
RUNTIME="$(mktemp -d /tmp/koala-w06a.XXXXXX)"
mkdir -p "$EVIDENCE/work" "$RUNTIME/api"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w06a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w06a/swiftpm-module-cache"

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$RUNTIME"
}
trap cleanup EXIT

swift test --disable-sandbox --filter KoalaSecretsTests \
  >"$EVIDENCE/focused-tests.txt" 2>&1
swift build --disable-sandbox --product koala-secrets-fixture \
  >"$EVIDENCE/fixture-build.txt" 2>&1
BIN="$ROOT/.build/arm64-apple-macosx/debug/koala-secrets-fixture"
SOCKET="$RUNTIME/api/koala.sock"
READY="$RUNTIME/ready"
KEYCHAIN="$RUNTIME/secrets.keychain-db"
PASSWORD="koala-w06a-fixture"

python3 - "$RUNTIME/secret-one" "$RUNTIME/secret-two" <<'PY'
import secrets, sys
open(sys.argv[1], "wb").write(b"w06a-" + secrets.token_bytes(47))
open(sys.argv[2], "wb").write(b"replacement-" + secrets.token_bytes(71))
PY
chmod 600 "$RUNTIME/secret-one" "$RUNTIME/secret-two"

start_fixture() {
  local mode="$1" expected_uid="$2" socket="$3" ready="$4" label="$5"
  rm -f "$ready"
  env -i PATH=/usr/bin:/bin TMPDIR="$RUNTIME" \
    "$BIN" serve "$socket" "$expected_uid" "$ready" "$KEYCHAIN" "$PASSWORD" "$mode" \
    >"$EVIDENCE/$label.stdout" 2>"$EVIDENCE/$label.stderr" &
  FIXTURE_PID=$!
  PIDS+=("$FIXTURE_PID")
  for _ in $(seq 1 250); do
    [[ -f "$ready" ]] && break
    kill -0 "$FIXTURE_PID" 2>/dev/null || { cat "$EVIDENCE/$label.stderr"; exit 1; }
    sleep 0.02
  done
  [[ -f "$ready" ]]
}

stop_fixture() {
  kill "$FIXTURE_PID"
  wait "$FIXTURE_PID" 2>/dev/null || true
}

request() {
  local name="$1"; shift
  curl --silent --show-error --unix-socket "$SOCKET" \
    --dump-header "$EVIDENCE/$name.headers" --output "$EVIDENCE/$name.json" \
    --write-out '%{http_code}' "$@" >"$EVIDENCE/$name.status"
}

start_fixture create "$(id -u)" "$SOCKET" "$READY" first
ps eww -p "$FIXTURE_PID" >"$EVIDENCE/fixture-process.txt"

request upload -X POST -H 'Content-Type: application/octet-stream' \
  --data-binary "@$RUNTIME/secret-one" http://localhost/v1/secrets/build-token
request metadata http://localhost/v1/secrets/build-token
curl --silent --show-error --unix-socket "$SOCKET" -X POST \
  -H 'Content-Type: application/octet-stream' --data-binary "@$RUNTIME/secret-two" \
  http://localhost/v1/secrets/build-token >/dev/null
request lost-receipt-metadata http://localhost/v1/secrets/build-token

CURL_PIDS=()
for index in $(seq 1 8); do
  cp "$RUNTIME/secret-two" "$RUNTIME/concurrent-$index"
  printf '%s' "$index" >>"$RUNTIME/concurrent-$index"
  curl --silent --show-error --unix-socket "$SOCKET" -X POST \
    -H 'Content-Type: application/octet-stream' \
    --data-binary "@$RUNTIME/concurrent-$index" \
    http://localhost/v1/secrets/build-token >"$EVIDENCE/concurrent-$index.json" &
  CURL_PIDS+=("$!")
done
for pid in "${CURL_PIDS[@]}"; do wait "$pid"; done

request stable-replace -X POST -H 'Content-Type: application/octet-stream' \
  --data-binary "@$RUNTIME/secret-two" http://localhost/v1/secrets/build-token
security find-generic-password -s dev.koala.guest-secret.v1 "$KEYCHAIN" \
  >"$EVIDENCE/named-keychain.txt" 2>"$EVIDENCE/named-keychain.stderr"
if security find-generic-password -s dev.koala.registry.v1 "$KEYCHAIN" \
  >"$EVIDENCE/registry-keychain.txt" 2>"$EVIDENCE/registry-keychain.stderr"; then
  printf 'unexpected registry credential\n' >&2
  exit 1
else
  printf '%s\n' "$?" >"$EVIDENCE/registry-keychain.status"
fi

stop_fixture
start_fixture open "$(id -u)" "$SOCKET" "$READY" restarted
request restarted-metadata http://localhost/v1/secrets/build-token
"$BIN" check "$KEYCHAIN" "$PASSWORD" build-token <"$RUNTIME/secret-two" \
  >"$EVIDENCE/direct-check.json" 2>"$EVIDENCE/direct-check.stderr"

request invalid-content-type -X POST -H 'Content-Type: text/plain' \
  --data-binary "@$RUNTIME/secret-two" http://localhost/v1/secrets/build-token
request query-rejected -X POST -H 'Content-Type: application/octet-stream' \
  --data-binary "@$RUNTIME/secret-two" 'http://localhost/v1/secrets/build-token?copy=1'
request encoding-rejected -X POST -H 'Content-Type: application/octet-stream' \
  -H 'Content-Encoding: identity' --data-binary "@$RUNTIME/secret-two" \
  http://localhost/v1/secrets/build-token
request idempotency-rejected -X POST -H 'Content-Type: application/octet-stream' \
  -H 'Idempotency-Key: forbidden' --data-binary "@$RUNTIME/secret-two" \
  http://localhost/v1/secrets/build-token
request invalid-name -X POST -H 'Content-Type: application/octet-stream' \
  --data-binary "@$RUNTIME/secret-two" http://localhost/v1/secrets/.hidden
request empty -X POST -H 'Content-Type: application/octet-stream' \
  --data-binary '' http://localhost/v1/secrets/empty
dd if=/dev/zero of="$RUNTIME/oversized" bs=65537 count=1 2>/dev/null
request oversized -X POST -H 'Content-Type: application/octet-stream' \
  --data-binary "@$RUNTIME/oversized" http://localhost/v1/secrets/large

request lock -X POST -H 'Content-Type: application/json' --data '{}' \
  http://localhost/v1/test/keychain/lock
request denied http://localhost/v1/secrets/build-token
stop_fixture

BAD_SOCKET="$RUNTIME/api/unauthorized.sock"
BAD_READY="$RUNTIME/bad-ready"
SOCKET="$BAD_SOCKET"
start_fixture open "$(( $(id -u) + 1 ))" "$BAD_SOCKET" "$BAD_READY" unauthorized
request unauthorized http://localhost/v1/secrets/build-token
stop_fixture

SOCKET="$RUNTIME/api/koala.sock"
start_fixture open "$(id -u)" "$SOCKET" "$READY" final
request before-delete http://localhost/v1/secrets/build-token
request delete -X DELETE http://localhost/v1/secrets/build-token
request delete-again -X DELETE http://localhost/v1/secrets/build-token
stop_fixture
start_fixture open "$(id -u)" "$SOCKET" "$READY" after-delete
request deleted-after-restart http://localhost/v1/secrets/build-token
stop_fixture

cp -R "$RUNTIME/api/state" "$EVIDENCE/work/state"
python3 "$SCRIPT_DIR/validate_w06a.py" "$ROOT" "$EVIDENCE" \
  "$RUNTIME/secret-one" "$RUNTIME/secret-two" | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
xcodebuild -version >"$EVIDENCE/xcode-version.txt"
xcrun swift --version >"$EVIDENCE/swift-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
