#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/c02/evidence/$STAMP"
BUILD="$ROOT/.artifacts/c02/build"
RUNTIME="$(mktemp -d /tmp/koala-c02.XXXXXX)"
mkdir -p "$EVIDENCE/work"

export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c02/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c02/swiftpm-module-cache"

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    command="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    if [[ "$command" == *koala-api-fixture* ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$RUNTIME"
}
trap cleanup EXIT

swift test --no-parallel --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/swift-test.txt"
swift build --product koala-api-fixture --scratch-path "$BUILD" \
  > "$EVIDENCE/swift-build.txt" 2>&1
BIN="$BUILD/arm64-apple-macosx/debug/koala-api-fixture"

start_server() {
  local name="$1" state="$2" socket="$3" uid="$4" maximum="$5" extra="${6:-}"
  local ready="$RUNTIME/$name.ready"
  rm -f "$ready"
  if [[ -n "$extra" ]]; then
    "$BIN" serve "$state" "$socket" "$uid" "$maximum" "$ready" "$extra" \
      >"$EVIDENCE/$name.stdout" 2>"$EVIDENCE/$name.stderr" &
  else
    "$BIN" serve "$state" "$socket" "$uid" "$maximum" "$ready" \
      >"$EVIDENCE/$name.stdout" 2>"$EVIDENCE/$name.stderr" &
  fi
  SERVER_PID=$!
  PIDS+=("$SERVER_PID")
  for _ in $(seq 1 250); do
    [[ -f "$ready" ]] && return 0
    kill -0 "$SERVER_PID" 2>/dev/null || return 1
    sleep 0.02
  done
  return 1
}

stop_server() {
  local pid="$1"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

request() {
  local name="$1" socket="$2"
  shift 2
  curl --silent --show-error --unix-socket "$socket" \
    --dump-header "$EVIDENCE/$name.headers" --output "$EVIDENCE/$name.json" \
    --write-out '%{http_code}' "$@" > "$EVIDENCE/$name.status"
}

MAIN_STATE="$EVIDENCE/work/main-state"
MAIN_SOCKET="$RUNTIME/main/koala.sock"
start_server main "$MAIN_STATE" "$MAIN_SOCKET" "$(id -u)" 4
MAIN_PID="$SERVER_PID"

request system "$MAIN_SOCKET" http://localhost/v1/system
python3 - "$RUNTIME/main" "$MAIN_SOCKET" "$EVIDENCE/socket-metadata.json" <<'PY'
import json, os, stat, sys
directory, socket, output = map(os.path.abspath, sys.argv[1:])
ds, ss = os.lstat(directory), os.lstat(socket)
json.dump({
  "directoryMode": oct(stat.S_IMODE(ds.st_mode)), "directoryUID": ds.st_uid,
  "socketMode": oct(stat.S_IMODE(ss.st_mode)), "socketUID": ss.st_uid,
  "socketIsSocket": stat.S_ISSOCK(ss.st_mode),
}, open(output, "w"), sort_keys=True, indent=2)
open(output, "a").write("\n")
PY
(lsof -nP -a -p "$MAIN_PID" -iTCP -sTCP:LISTEN || true) > "$EVIDENCE/tcp-listeners.txt"
(lsof -nP -a -p "$MAIN_PID" -U || true) > "$EVIDENCE/unix-listeners.txt"

JSON_HEADER=(-H 'Content-Type: application/json')
request mutation-first "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'Idempotency-Key: normal-key' \
  --data '{"value":"normal-resource"}' http://localhost/v1/test/mutations
request mutation-retry "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'Idempotency-Key: normal-key' \
  --data '{"value":"normal-resource"}' http://localhost/v1/test/mutations
request mutation-conflict "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'Idempotency-Key: normal-key' \
  --data '{"value":"different"}' http://localhost/v1/test/mutations
request mutation-header-conflict "$MAIN_SOCKET" "${JSON_HEADER[@]}" \
  -H 'Idempotency-Key: normal-key' -H 'If-Match: "generation-1"' \
  --data '{"value":"normal-resource"}' http://localhost/v1/test/mutations
request mutation-pending "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'Idempotency-Key: pending-key' \
  --data '{"value":"pending-resource"}' http://localhost/v1/test/mutations
OPERATION_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["operationId"])' "$EVIDENCE/mutation-first.json")"
request operation-get "$MAIN_SOCKET" "http://localhost/v1/operations/$OPERATION_ID"
request operation-cancel "$MAIN_SOCKET" "${JSON_HEADER[@]}" --data '{}' \
  "http://localhost/v1/operations/$OPERATION_ID/cancel"
request operation-complete "$MAIN_SOCKET" "${JSON_HEADER[@]}" --data '{}' \
  "http://localhost/v1/test/operations/$OPERATION_ID/complete"
request operation-cancel-terminal "$MAIN_SOCKET" "${JSON_HEADER[@]}" --data '{}' \
  "http://localhost/v1/operations/$OPERATION_ID/cancel"
request prune-future "$MAIN_SOCKET" "${JSON_HEADER[@]}" \
  --data '{"at":"2099-01-01T00:00:00Z"}' http://localhost/v1/test/prune

request lifecycle-no-etag "$MAIN_SOCKET" "${JSON_HEADER[@]}" --data '{}' \
  http://localhost/v1/test/lifecycle
request lifecycle-current "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'If-Match: "generation-1"' \
  --data '{}' http://localhost/v1/test/lifecycle
request lifecycle-stale "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'If-Match: "generation-0"' \
  --data '{}' http://localhost/v1/test/lifecycle
request replacement-missing "$MAIN_SOCKET" "${JSON_HEADER[@]}" --request PUT --data '{}' \
  http://localhost/v1/test/replacement
request replacement-current "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'If-Match: "generation-1"' \
  --request PUT --data '{}' http://localhost/v1/test/replacement

request duplicate-json "$MAIN_SOCKET" "${JSON_HEADER[@]}" --data '{"value":"a","value":"b"}' \
  http://localhost/v1/test/mutations
request unknown-field "$MAIN_SOCKET" "${JSON_HEADER[@]}" --data '{"value":"a","typo":true}' \
  http://localhost/v1/test/mutations
request wrong-content-type "$MAIN_SOCKET" -H 'Content-Type: text/plain' --data '{}' \
  http://localhost/v1/test/mutations
request duplicate-header "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'Idempotency-Key: one' \
  -H 'idempotency-key: two' --data '{"value":"a"}' http://localhost/v1/test/mutations

OVERSIZE="$RUNTIME/oversize.json"
python3 - "$OVERSIZE" <<'PY'
import sys
open(sys.argv[1], 'wb').write(b'{"value":"' + b'x' * (1024 * 1024) + b'"}')
PY
set +e
request oversized "$MAIN_SOCKET" "${JSON_HEADER[@]}" -H 'Expect:' \
  --data-binary "@$OVERSIZE" http://localhost/v1/test/mutations
OVERSIZE_CURL_EXIT=$?
set -e
printf '%s\n' "$OVERSIZE_CURL_EXIT" > "$EVIDENCE/oversized.curl-exit"

request page-one "$MAIN_SOCKET" 'http://localhost/v1/test/items?limit=2'
CURSOR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["nextCursor"])' "$EVIDENCE/page-one.json")"
request page-two "$MAIN_SOCKET" "http://localhost/v1/test/items?cursor=$CURSOR"
TAMPERED="A${CURSOR:1}"
request page-tampered "$MAIN_SOCKET" "http://localhost/v1/test/items?cursor=$TAMPERED"

stop_server "$MAIN_PID"

CRASH_STATE="$EVIDENCE/work/crash-state"
CRASH_SOCKET="$RUNTIME/crash/koala.sock"
start_server crash "$CRASH_STATE" "$CRASH_SOCKET" "$(id -u)" 4 --crash-after-receipt
CRASH_PID="$SERVER_PID"
set +e
curl --silent --show-error --unix-socket "$CRASH_SOCKET" "${JSON_HEADER[@]}" \
  -H 'Idempotency-Key: crash-key' --data '{"value":"crash-resource"}' \
  http://localhost/v1/test/mutations > "$EVIDENCE/crash-client.stdout" \
  2> "$EVIDENCE/crash-client.stderr"
CRASH_CURL_EXIT=$?
wait "$CRASH_PID"
CRASH_PROCESS_EXIT=$?
set -e
printf '%s\n' "$CRASH_CURL_EXIT" > "$EVIDENCE/crash-client.exit"
printf '%s\n' "$CRASH_PROCESS_EXIT" > "$EVIDENCE/crash-process.exit"
start_server crash-restart "$CRASH_STATE" "$CRASH_SOCKET" "$(id -u)" 4
CRASH_RESTART_PID="$SERVER_PID"
request crash-retry "$CRASH_SOCKET" "${JSON_HEADER[@]}" -H 'Idempotency-Key: crash-key' \
  --data '{"value":"crash-resource"}' http://localhost/v1/test/mutations
stop_server "$CRASH_RESTART_PID"

PEER_STATE="$EVIDENCE/work/peer-state"
PEER_SOCKET="$RUNTIME/peer/koala.sock"
start_server peer "$PEER_STATE" "$PEER_SOCKET" "$(( $(id -u) + 1 ))" 2
PEER_PID="$SERVER_PID"
request unauthorized-peer "$PEER_SOCKET" http://localhost/v1/system
stop_server "$PEER_PID"

OVERLOAD_STATE="$EVIDENCE/work/overload-state"
OVERLOAD_SOCKET="$RUNTIME/overload/koala.sock"
start_server overload "$OVERLOAD_STATE" "$OVERLOAD_SOCKET" "$(id -u)" 1
OVERLOAD_PID="$SERVER_PID"
curl --silent --show-error --unix-socket "$OVERLOAD_SOCKET" "${JSON_HEADER[@]}" \
  --data '{"milliseconds":1200}' http://localhost/v1/test/hold \
  > "$EVIDENCE/hold.json" 2> "$EVIDENCE/hold.stderr" &
HOLD_PID=$!
sleep 0.2
request overloaded "$OVERLOAD_SOCKET" http://localhost/v1/system
wait "$HOLD_PID"
stop_server "$OVERLOAD_PID"

python3 "$SCRIPT_DIR/validate_c02.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
sw_vers > "$EVIDENCE/sw-vers.txt"
xcodebuild -version > "$EVIDENCE/xcode-version.txt"
xcrun swift --version > "$EVIDENCE/swift-version.txt"
curl --version | head -n 1 > "$EVIDENCE/curl-version.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
