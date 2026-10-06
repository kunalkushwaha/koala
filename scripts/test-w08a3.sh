#!/bin/bash
# W08A3: koala-manager with the log spool, producers and audit projector on
# real lean and full guests: exact output capture with no client attached,
# a manager kill during output, serial capture and audit rows.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w08a3/evidence/$STAMP"
BUILD="${KOALA_W08A3_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w08a3-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/spool" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w08a3/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w08a3/swiftpm-module-cache"
REGISTRY_PID=""
cleanup() {
  [[ -n "${MANAGER_PID:-}" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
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
  --tag koala-w08a3-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w08a3-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w08a3-${TOKEN:0:8}" koala-w08a3-guest-builder >/dev/null
docker cp "koala-w08a3-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-w08a3-${TOKEN:0:8}" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# Local test registry (C04 fixture) pinned by leaf certificate.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" <<'PY'
import json, sys
path, pin = sys.argv[1], sys.argv[2]
config = json.load(open(path)); config["registryLeafSHA256"] = pin
json.dump(config, open(path, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

start_manager() {
  "$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && return 0; sleep 0.5; done
  echo "manager not ready" >&2; return 1
}
call() {
  local name="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s -o "$EVIDENCE/api/$name.json" -w '%{http_code}' --unix-socket "$SOCK" -X "$method")
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$body"); fi
  curl "${args[@]}" "http://koala$path" >"$EVIDENCE/api/$name.status" || echo 000 >"$EVIDENCE/api/$name.status"
}
cli() {
  local name="$1"; shift
  set +e
  "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
jf() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
wait_op() {
  for _ in $(seq 900); do
    call "$1" GET "/v1/operations/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in succeeded|failed|cancelled) return 0;; esac
    sleep 0.5
  done
}
wait_exec() {
  for _ in $(seq 900); do
    call "$1" GET "/v1/executions/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in completed|failed) return 0;; esac
    sleep 0.5
  done
}
python3 - "$RUN/manager.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1])); config["logs"] = {"perRunMiB": 16, "totalMiB": 256, "completedRetentionHours": 24}
json.dump(config, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
start_manager

# 1. A lean job: stdout and stderr with terminal controls, no client attached.
JOB_SCRIPT='i=0; while [ $i -lt 300 ]; do printf "out %04d \\033[2J\\001\\n" $i; printf "err %04d\\n" $i >&2; i=$((i+1)); done'
call job POST /v1/jobs "{\"name\":\"noisy-job\",\"mode\":\"job\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"$REGISTRY/tools/busybox:v1\",\"platform\":\"linux/arm64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024},\"process\":{\"arguments\":[\"/bin/sh\",\"-c\",$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$JOB_SCRIPT")]}}"
wait_op job-op "$(jf "$EVIDENCE/api/job.json" '["operationId"]')"

# 2. A full environment: a burst exec, then a slow exec across a manager kill.
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"full-box","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}}' >"$RUN/full.json"
cli create create -f "$RUN/full.json" --wait
cli start start full-box --wait --timeout 900
cli inspect --json inspect full-box
VM="$(jf "$EVIDENCE/cli/inspect.out" '["id"]')"
RUN1="$(jf "$EVIDENCE/cli/inspect.out" '["currentRunId"]')"
BURST='i=0; while [ $i -lt 2000 ]; do echo "burst-$i-abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz"; i=$((i+1)); done'
call burst POST "/v1/vms/$VM/executions" "{\"runId\":\"$RUN1\",\"arguments\":[\"/bin/sh\",\"-c\",$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$BURST")],\"timeoutSeconds\":120}"
wait_exec burst-result "$(jf "$EVIDENCE/api/burst.json" '["executionId"]')"
SLOW='i=0; while [ $i -lt 120 ]; do echo "slow-$i"; sleep 0.1; i=$((i+1)); done'
call slow POST "/v1/vms/$VM/executions" "{\"runId\":\"$RUN1\",\"arguments\":[\"/bin/sh\",\"-c\",$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$SLOW")],\"timeoutSeconds\":120}"
sleep 4
kill -9 "$MANAGER_PID"; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
sleep 3
start_manager
wait_exec slow-result "$(jf "$EVIDENCE/api/slow.json" '["executionId"]')"
sleep 3   # the producers' next ticks
cp "$RUN/rt/$RUN1/serial.log" "$EVIDENCE/full-serial.log" 2>/dev/null || true
cli stop stop full-box --wait --timeout 300
cli rm rm full-box --wait --timeout 300
sleep 3
kill -TERM "$MANAGER_PID"; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
sleep 1
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
mkdir -p "$EVIDENCE/spool/state"
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/spool/state/state.sqlite3'"
sqlite3 "$EVIDENCE/spool/state/state.sqlite3" 'PRAGMA journal_mode=DELETE;' >/dev/null
cp -R "$RUN/roots/state/logs" "$EVIDENCE/spool/logs"
printf '%s' "$JOB_SCRIPT" >"$EVIDENCE/job-script.txt"

python3 "$SCRIPT_DIR/validate_w08a3.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"; [[ -n "${KOALA_W08A3_QUICK:-}" ]] && exit 0
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w08a3.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w08a3/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w08a3.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' ! -name '*.seg' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
