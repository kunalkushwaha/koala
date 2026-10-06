#!/bin/bash
# C11: the production koala-manager executable composing every service,
# driven by the koala CLI and curl on real full guests, with restart.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c11/evidence/$STAMP"
BUILD="${KOALA_C11_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-c11-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c11/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c11/swiftpm-module-cache"
MANAGER_PID=""
cleanup() {
  [[ -n "$MANAGER_PID" ]] && kill "$MANAGER_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
codesign -d --entitlements :- "$MANAGER" >"$EVIDENCE/manager-entitlements.plist" 2>/dev/null
APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"
cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor \
  --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-c11-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-c11-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-c11-${TOKEN:0:8}" koala-c11-guest-builder >/dev/null
docker cp "koala-c11-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-c11-${TOKEN:0:8}" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

start_manager() {
  "$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && return 0; sleep 0.5; done
  echo "manager not ready" >&2; return 1
}
call() {
  local name="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s -o "$EVIDENCE/api/$name.json" -D "$EVIDENCE/api/$name.headers" -w '%{http_code}'
              --unix-socket "$SOCK" -X "$method")
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$body"); fi
  curl "${args[@]}" "http://koala$path" >"$EVIDENCE/api/$name.status"
}
cli() {
  local name="$1"; shift
  set +e
  "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
field() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
exec_in() {  # NAME VM RUN SCRIPT
  call "$1" POST "/v1/vms/$2/executions" "{\"runId\":\"$3\",\"arguments\":[\"/bin/sh\",\"-c\",\"$4\"],\"timeoutSeconds\":60}"
  local id; id="$(field "$EVIDENCE/api/$1.json" '["executionId"]')"
  for _ in $(seq 120); do
    call "$1-result" GET "/v1/executions/$id"
    case "$(field "$EVIDENCE/api/$1-result.json" '["state"]')" in completed|failed) return 0;; esac
    sleep 0.5
  done
}

start_manager
call system GET /v1/system
set +e
"$MANAGER" --config "$RUN/manager.json" >"$EVIDENCE/second-manager.log" 2>&1
echo $? >"$EVIDENCE/second-manager.exit"
set -e
call secret-missing GET /v1/secrets/absent-name
call images GET /v1/images
call volumes GET /v1/volumes

printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"full-box","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}}' >"$RUN/full.json"
cli create create -f "$RUN/full.json" --wait
cli start start full-box --wait --timeout 600
cli inspect-1 --json inspect full-box
VM="$(field "$EVIDENCE/cli/inspect-1.out" '["id"]')"
RUN1="$(field "$EVIDENCE/cli/inspect-1.out" '["currentRunId"]')"
exec_in exec-1 "$VM" "$RUN1" 'test -S /var/run/docker.sock && uname -m'

# SIGTERM: the manager exits; the worker keeps its VM; the next manager re-adopts it.
WORKERS_BEFORE="$(pgrep -f -- "--run-dir $RUN/rt/" | sort | tr '\n' ' ')"
kill -TERM "$MANAGER_PID"; set +e; wait "$MANAGER_PID"; echo $? >"$EVIDENCE/term.exit"; set -e; MANAGER_PID=""
WORKERS_DOWN="$(pgrep -f -- "--run-dir $RUN/rt/" | sort | tr '\n' ' ')"
printf '%s\n%s\n' "$WORKERS_BEFORE" "$WORKERS_DOWN" >"$EVIDENCE/workers-across-restart.txt"
start_manager
cli inspect-2 --json inspect full-box
exec_in exec-2 "$VM" "$RUN1" 'uname -m'
cli stop stop full-box --wait
cli rm rm full-box --wait
kill -TERM "$MANAGER_PID"; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
sleep 1
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'"

python3 "$SCRIPT_DIR/validate_c11.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-c11.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/c11/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_c11.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
