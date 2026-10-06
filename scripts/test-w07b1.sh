#!/bin/bash
# W07B1: the VM definition API over a real Unix socket (curl), with real
# artifacts and storage: create, list, inspect, spec replacement, removal.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w07b1/evidence/$STAMP"
BUILD="${KOALA_W07B1_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w07b1/r/${TOKEN:0:8}"
RUN="/tmp/koala-w07b1-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$STAGING" "$RUN"
chmod 700 "$EVIDENCE" "$STAGING" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w07b1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w07b1/swiftpm-module-cache"
SERVER=""
cleanup() {
  [[ -n "$SERVER" ]] && kill "$SERVER" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for filter in KoalaJobsTests KoalaAPITests KoalaRuntimeTests KoalaRuntimeUpdateTests KoalaLifecycleStateTests; do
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
  --tag koala-w07b1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w07b1-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w07b1-${TOKEN:0:8}" koala-w07b1-guest-builder >/dev/null
docker cp "koala-w07b1-${TOKEN:0:8}:/koala-exec-status" "$STAGING/helper"
docker rm -f "koala-w07b1-${TOKEN:0:8}" >/dev/null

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
OTHER='{"name":"other-box","mode":"environment","image":{"kind":"oci","reference":"fixture/lean","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256}}'
JOB='{"name":"a-job","mode":"job","image":{"kind":"oci","reference":"fixture/lean","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256},"process":{"arguments":["true"]}}'
MISSING='{"name":"missing-image","mode":"environment","image":{"kind":"oci","reference":"no/such-image","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256}}'

serve
find "$OUT/storage" -type f | sort >"$EVIDENCE/storage-before.txt"
call volume POST /v1/volumes '{"name":"cache","sizeMiB":128}' 'Idempotency-Key: vol-1'
wait_op volume-op "$(field volume '["operationId"]')"
call create POST /v1/vms "$SPEC" 'Idempotency-Key: create-1'
call create-replay POST /v1/vms "$SPEC" 'Idempotency-Key: create-1'
call create-conflict POST /v1/vms "$OTHER" 'Idempotency-Key: create-1'
call create-job POST /v1/vms "$JOB"
VM="$(field create '["resourceId"]')"
wait_op create-op "$(field create '["operationId"]')"
call list GET /v1/vms
call inspect GET "/v1/vms/$VM"
ETAG1="$(etag inspect)"
find "$OUT/storage" -type f | sort >"$EVIDENCE/storage-created.txt"

SPEC2="${SPEC/\"memoryMiB\":512/\"memoryMiB\":768}"
call spec-missing PUT "/v1/vms/$VM/spec" "$SPEC2"
call spec-stale PUT "/v1/vms/$VM/spec" "$SPEC2" 'If-Match: "k1.stale"'
call spec-image PUT "/v1/vms/$VM/spec" "${SPEC2/fixture\/lean/other\/image}" "If-Match: $ETAG1"
call spec PUT "/v1/vms/$VM/spec" "$SPEC2" "If-Match: $ETAG1" 'Idempotency-Key: spec-1'
call spec-replay PUT "/v1/vms/$VM/spec" "$SPEC2" "If-Match: $ETAG1" 'Idempotency-Key: spec-1'
call spec-old-tag PUT "/v1/vms/$VM/spec" "$SPEC2" "If-Match: $ETAG1"
call inspect-2 GET "/v1/vms/$VM"

call missing POST /v1/vms "$MISSING"
wait_op missing-op "$(field missing '["operationId"]')"
MVM="$(field missing '["resourceId"]')"
call inspect-missing GET "/v1/vms/$MVM"

call delete-stale DELETE "/v1/vms/$VM" '' 'If-Match: "k1.stale"'
call delete DELETE "/v1/vms/$VM" '' "If-Match: $(etag inspect-2)"
wait_op delete-op "$(field delete '["operationId"]')"
call inspect-deleted GET "/v1/vms/$VM"
call volumes GET /v1/volumes
# A failure before the VM row exists leaves nothing; a recorded VM is removable.
if [[ "$(cat "$EVIDENCE/api/inspect-missing.status")" == 200 ]]; then
  call delete-missing DELETE "/v1/vms/$MVM"
  wait_op delete-missing-op "$(field delete-missing '["operationId"]')"
fi
call list-final GET /v1/vms
find "$OUT/storage" -type f | sort >"$EVIDENCE/storage-after.txt"

# A manager stopped right after accepting a create: restart must settle it.
call interrupted POST /v1/vms "$OTHER"
kill -9 "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=""
rm -f "$OUT/ready"
serve
wait_op interrupted-op "$(field interrupted '["operationId"]')"
call inspect-interrupted GET "/v1/vms/$(field interrupted '["resourceId"]')"
kill "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=""
sqlite3 "$OUT/state/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'"

python3 "$SCRIPT_DIR/validate_w07b1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w07b1.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w07b1/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w07b1.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
rm -rf "$OUT/artifacts" "$OUT/storage" "$OUT/scratch"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
