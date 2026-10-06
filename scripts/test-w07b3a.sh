#!/bin/bash
# W07B3A: the `koala` CLI and KoalaClient against a real manager socket
# (real guests) and a scripted stand-in for transport failures.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w07b3a/evidence/$STAMP"
BUILD="${KOALA_W07B3A_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w07b3a/r/${TOKEN:0:8}"
RUN="/tmp/koala-w07b3a-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$STAGING" "$RUN"
chmod 700 "$EVIDENCE" "$STAGING" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w07b3a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w07b3a/swiftpm-module-cache"
SERVER=""
cleanup() {
  [[ -n "$SERVER" ]] && kill "$SERVER" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for filter in KoalaClientTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-job-volume-success-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala 2>&1 | tee "$EVIDENCE/release-build-cli.txt"
KOALA="$STAGING/koala"
cp "$BUILD/arm64-apple-macosx/release/koala" "$KOALA"
BIN="$STAGING/koala-job-volume-success-fixture"
cp "$BUILD/arm64-apple-macosx/release/koala-job-volume-success-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
cp "$TOOLS/busybox" "$STAGING/busybox"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w07b3a-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w07b3a-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w07b3a-${TOKEN:0:8}" koala-w07b3a-guest-builder >/dev/null
docker cp "koala-w07b3a-${TOKEN:0:8}:/koala-exec-status" "$STAGING/helper"
docker rm -f "koala-w07b3a-${TOKEN:0:8}" >/dev/null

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

mkdir -p "$EVIDENCE/cli"
# cli NAME ARGS...: stdout, stderr and exit status of one invocation.
cli() {
  local name="$1"; shift
  set +e
  "$KOALA" "$@" >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
DOC() {
  printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"%s","mode":"environment","image":{"kind":"oci","reference":"fixture/lean","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256}}}' "$1" >"$RUN/$1.json"
}

serve
DOC dev-box; DOC twin
cli create --socket "$SOCK" create -f "$RUN/dev-box.json" --wait
cli create-json --socket "$SOCK" --json create -f "$RUN/twin.json" --wait
cli list --socket "$SOCK" list
cli list-json --socket "$SOCK" --json list
call curl-list GET "/v1/vms?limit=200"
cli start --socket "$SOCK" start dev-box --wait
cli inspect-json --socket "$SOCK" --json inspect dev-box
cli start-again --socket "$SOCK" --json start dev-box
cli stop --socket "$SOCK" --json stop dev-box --wait
# Live names are unique: a duplicate is refused at once.
sed 's/"twin"/"dev-box"/' "$RUN/twin.json" >"$RUN/dup.json"
cli create-dup --socket "$SOCK" create -f "$RUN/dup.json" --wait
DEV_ID="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["id"])' "$EVIDENCE/cli/inspect-json.out")"
cli by-id --socket "$SOCK" --json inspect "$DEV_ID"
# Ctrl-C stops only local waiting; the remote start completes.
set +e
"$KOALA" --socket "$SOCK" start "$DEV_ID" --wait >"$EVIDENCE/cli/interrupted.out" 2>"$EVIDENCE/cli/interrupted.err" &
CLI_PID=$!
for _ in $(seq 100); do grep -q 'accepted operation' "$EVIDENCE/cli/interrupted.err" && break; sleep 0.1; done
kill -INT "$CLI_PID"; wait "$CLI_PID"; echo $? >"$EVIDENCE/cli/interrupted.exit"
set -e
OPID="$(sed -n 's/^accepted operation \([0-9a-f-]*\) .*/\1/p' "$EVIDENCE/cli/interrupted.err")"
wait_op interrupted-op "$OPID"
cli stop-after-interrupt --socket "$SOCK" stop "$DEV_ID" --wait
cli rm --socket "$SOCK" rm "$DEV_ID" --wait
cli rm-twin --socket "$SOCK" rm twin --wait
cli usage start
printf 'x' >"$RUN/not-a-socket"
cli untrusted --socket "$RUN/not-a-socket" list
kill "$SERVER"; wait "$SERVER" 2>/dev/null || true; SERVER=""
cli no-manager --socket "$SOCK" list

# Scripted stand-in: lost receipts, unknown outcomes, hostile text.
for mode in lost-once lost-always hostile ambiguous; do
  FAKE="$RUN/fake-$mode/api.sock"; mkdir -p "$RUN/fake-$mode"; chmod 700 "$RUN/fake-$mode"
  python3 "$SCRIPT_DIR/fake_koala_server.py" "$FAKE" "$EVIDENCE/fake-$mode.log" "$mode" &
  FAKE_PID=$!
  for _ in $(seq 50); do [[ -S "$FAKE" ]] && break; sleep 0.1; done
  if [[ "$mode" == ambiguous ]]; then
    cli ambiguous --socket "$FAKE" inspect dev
  elif [[ "$mode" == hostile ]]; then
    cli hostile-list --socket "$FAKE" list
    cli hostile-error --socket "$FAKE" inspect 11111111-1111-4111-8111-111111111111
  else
    cli "fake-$mode" --socket "$FAKE" start 11111111-1111-4111-8111-111111111111
  fi
  kill "$FAKE_PID"; wait "$FAKE_PID" 2>/dev/null || true
done
sqlite3 "$OUT/state/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'"

python3 "$SCRIPT_DIR/validate_w07b3a.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w07b3a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w07b3a/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w07b3a.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
rm -rf "$OUT/artifacts" "$OUT/storage" "$OUT/scratch"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
