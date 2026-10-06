#!/bin/bash
# W07B2: VM start/stop over a real Unix socket (curl) with real workers and
# guests: keyed replay, preconditions, crash and restart, interrupted start.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w07b2/evidence/$STAMP"
BUILD="${KOALA_W07B2_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w07b2/r/${TOKEN:0:8}"
RUN="/tmp/koala-w07b2-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$STAGING" "$RUN"
chmod 700 "$EVIDENCE" "$STAGING" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w07b2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w07b2/swiftpm-module-cache"
SERVER=""
cleanup() {
  [[ -n "$SERVER" ]] && kill "$SERVER" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for filter in KoalaJobsTests KoalaManagerTests KoalaLifecycleStateTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-volume-success-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
BIN="$STAGING/koala-job-volume-success-fixture"
cp "$BUILD/arm64-apple-macosx/release/koala-job-volume-success-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
cp "$TOOLS/busybox" "$STAGING/busybox"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w07b2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w07b2-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w07b2-${TOKEN:0:8}" koala-w07b2-guest-builder >/dev/null
docker cp "koala-w07b2-${TOKEN:0:8}:/koala-exec-status" "$STAGING/helper"
docker rm -f "koala-w07b2-${TOKEN:0:8}" >/dev/null

OUT="$EVIDENCE/server"
SOCK="$RUN/api.sock"
serve() {
  "$BIN" vm-api "$OUT" "$F02" "$F08" "$STAGING/busybox" "$STAGING/helper" "$BIN" "$RUN/rt" "$SOCK" \
    >>"$EVIDENCE/server.stdout" 2>>"$EVIDENCE/server.stderr" &
  SERVER=$!
  for _ in $(seq 240); do [[ -S "$SOCK" && -f "$OUT/ready" ]] && return 0; sleep 0.5; done
  echo "server not ready" >&2; return 1
}
# call NAME METHOD PATH [BODY] [HEADER...]: response body and status into api/NAME.*
call() {
  local name="$1" method="$2" path="$3" body="${4:-}"; shift 4 || shift $#
  local args=(-s -o "$EVIDENCE/api/$name.json" -D "$EVIDENCE/api/$name.headers" -w '%{http_code}'
              --unix-socket "$SOCK" -X "$method")
  for header in "$@"; do args+=(-H "$header"); done
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$body"); fi
  curl "${args[@]}" "http://koala$path" >"$EVIDENCE/api/$name.status"
}
field() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$EVIDENCE/api/$1.json"; }
etag() { awk -F': ' 'tolower($1)=="etag"{print $2}' "$EVIDENCE/api/$1.headers" | tr -d '\r'; }
wait_op() {
  for _ in $(seq 240); do
    call "$1" GET "/v1/operations/$2"
    case "$(field "$1" '["state"]')" in succeeded|failed|cancelled) return 0;; esac
    sleep 0.5
  done
}

SPEC='{"name":"dev-box","mode":"environment","image":{"kind":"oci","reference":"fixture/lean","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256},"volumes":[{"name":"cache","destination":"/cache","readOnly":false}]}'
workers() { pgrep -f -- "--run-dir $RUN/rt/" || true; }

serve
call volume POST /v1/volumes '{"name":"cache","sizeMiB":128}' 'Idempotency-Key: vol-1'
wait_op volume-op "$(field volume '["operationId"]')"
call create POST /v1/vms "$SPEC" 'Idempotency-Key: create-1'
VM="$(field create '["resourceId"]')"
wait_op create-op "$(field create '["operationId"]')"

call start POST "/v1/vms/$VM/start" '{}' 'Idempotency-Key: start-1'
call start-replay POST "/v1/vms/$VM/start" '{}' 'Idempotency-Key: start-1'
wait_op start-op "$(field start '["operationId"]')"
call inspect-running GET "/v1/vms/$VM"
call start-again POST "/v1/vms/$VM/start" '{}'
call spec-running PUT "/v1/vms/$VM/spec" "$SPEC" "If-Match: $(etag inspect-running)"
call delete-running DELETE "/v1/vms/$VM"
call stop-stale POST "/v1/vms/$VM/stop" '{}' 'If-Match: "k1.stale"'
call stop POST "/v1/vms/$VM/stop" '{}' "If-Match: $(etag inspect-running)" 'Idempotency-Key: stop-1'
wait_op stop-op "$(field stop '["operationId"]')"
call inspect-stopped GET "/v1/vms/$VM"
call stop-again POST "/v1/vms/$VM/stop" '{}'

# A worker crash while the manager is down: recovery confirms Failed and the
# VM starts again through the API (C09E).
call start-2 POST "/v1/vms/$VM/start" '{}'
wait_op start-2-op "$(field start-2 '["operationId"]')"
RUN2="$(field start-2-op '["result"]["runId"]')"
WORKER="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["pid"])' "$RUN/rt/$RUN2/process.json")"
kill -9 "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=""
kill -9 "$WORKER"
for _ in $(seq 100); do kill -0 "$WORKER" 2>/dev/null || break; sleep 0.1; done
printf '%s %s\n' "$WORKER" "$(kill -0 "$WORKER" 2>/dev/null && echo alive || echo gone)" >"$EVIDENCE/crashed-worker.txt"
rm -f "$OUT/ready"
serve
call inspect-recovered GET "/v1/vms/$VM"
call start-3 POST "/v1/vms/$VM/start" '{}'
wait_op start-3-op "$(field start-3 '["operationId"]')"
call stop-3 POST "/v1/vms/$VM/stop" '{}'
wait_op stop-3-op "$(field stop-3 '["operationId"]')"

# The manager stopped right after accepting a start: restart settles it.
call start-4 POST "/v1/vms/$VM/start" '{}'
kill -9 "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=""
rm -f "$OUT/ready"
serve
wait_op start-4-op "$(field start-4 '["operationId"]')"
call inspect-after-interrupt GET "/v1/vms/$VM"
# Running is stopped; TerminationUnknown (manager died before the worker's
# control channel existed) is resolved by an explicit stop (W07C).
if [[ "$(field inspect-after-interrupt '["observedState"]')" =~ ^(Running|TerminationUnknown)$ ]]; then
  call stop-4 POST "/v1/vms/$VM/stop" '{}'
  wait_op stop-4-op "$(field stop-4 '["operationId"]')"
fi
call inspect-final GET "/v1/vms/$VM"
call delete DELETE "/v1/vms/$VM"
wait_op delete-op "$(field delete '["operationId"]')"
call volumes GET /v1/volumes
kill "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=""
sleep 1
workers >"$EVIDENCE/workers-after.txt"
sqlite3 "$OUT/state/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'"

python3 "$SCRIPT_DIR/validate_w07b2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w07b2.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w07b2/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w07b2.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
rm -rf "$OUT/artifacts" "$OUT/storage" "$OUT/scratch"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
