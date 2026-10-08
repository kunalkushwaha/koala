#!/bin/bash
# W09B1: the disposable CI journey on a lean guest through the launchd
# production manager: input copied into a waiting `run` job, results copied
# out, byte-exact output, the exit matrix, Ctrl-C, a manager SIGKILL and a
# worker SIGKILL mid-job, and cleanup only after a confirmed stop.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w09b1/evidence/$STAMP"
BUILD="${KOALA_W09B1_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w09b1-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09b1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09b1/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
INSTALLED=""
REGISTRY_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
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
  --tag koala-w09b1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w09b1-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w09b1-${TOKEN:0:8}" koala-w09b1-guest-builder >/dev/null
docker cp "koala-w09b1-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w09b1-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w09b1-${TOKEN:0:8}" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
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

# The test installation (R02 owns real installation), with the helper.
python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config["networkHelper"] = sys.argv[2]
json.dump(config, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" <<'PY'
import plistlib, sys
plist, manager, config, log = sys.argv[1:5]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log}, handle)
PY
chmod 644 "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
INSTALLED=1

cli() {
  local name="$1"; shift
  set +e
  "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
call() {
  local name="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s -o "$EVIDENCE/api/$name.json" -w '%{http_code}' --unix-socket "$SOCK" -X "$method")
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$body"); fi
  curl "${args[@]}" "http://koala$path" >"$EVIDENCE/api/$name.status" || echo 000 >"$EVIDENCE/api/$name.status"
}
jf() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
quote() { python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"; }
wait_op() {
  for _ in $(seq 1200); do
    call "$1" GET "/v1/operations/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in succeeded|failed|cancelled) return 0;; esac
    sleep 0.5
  done
}
wait_exec() {
  for _ in $(seq 1200); do
    call "$1" GET "/v1/executions/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in completed|failed) return 0;; esac
    sleep 0.5
  done
}
exec_in() {  # NAME VM RUN SCRIPT
  call "$1" POST "/v1/vms/$2/executions" "{\"runId\":\"$3\",\"arguments\":[\"/bin/sh\",\"-c\",$(quote "$4")],\"timeoutSeconds\":300}"
}
manager_pid() { pgrep -f -- "$MANAGER --config" | head -1; }

helpers() { { pgrep -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net --production" || true; } | sort -n | tr "\n" " "; }
vm_doc() {  # NAME NETWORK_JSON
  printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"%s","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},"network":%s}}' \
    "$1" "$REGISTRY" "$2" >"$RUN/$1.json"
}
state() { "$KOALA" --socket "$SOCK" inspect --json "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["observedState"])' 2>/dev/null; }
wait_state() {  # VM STATE SECONDS
  for _ in $(seq $(( $3 * 2 ))); do [[ "$(state "$1")" == "$2" ]] && return 0; sleep 0.5; done; return 1
}
probe() {  # NAME VM SCRIPT: exit code and output into probes/
  local vm="$2" run
  run="$("$KOALA" --socket "$SOCK" inspect --json "$vm" | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"])')"
  exec_in "probe-$1" "$(cat "$RUN/id-$vm")" "$run" "$3"
  local id; id="$(jf "$EVIDENCE/api/probe-$1.json" '["executionId"]' 2>/dev/null || true)"
  if [[ -z "$id" ]]; then echo "no-exec" >"$EVIDENCE/probes/$1.exit"; return; fi
  wait_exec "probe-$1-result" "$id"
  jf "$EVIDENCE/api/probe-$1-result.json" '.get("exitCode")' >"$EVIDENCE/probes/$1.exit" 2>/dev/null || echo none >"$EVIDENCE/probes/$1.exit"
  "$KOALA" --socket "$SOCK" logs "$(cat "$RUN/id-$vm")" --run "$run" --execution "$id" >"$EVIDENCE/probes/$1.out" 2>&1 || true
}

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
jfield() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }
wait_running() {  # VM_ID SECONDS
  for _ in $(seq $(( $2 * 2 ))); do
    [[ "$(K inspect --json "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("observedState",""))' 2>/dev/null)" == Running ]] && return 0
    sleep 0.5
  done; return 1
}
gone() {  # VM_ID: deleted (inspect 404) within 120 s
  for _ in $(seq 240); do K inspect --json "$1" >/dev/null 2>&1 || return 0; sleep 0.5; done; return 1
}
IMAGE="$REGISTRY/tools/busybox:v1"
mkdir -p "$EVIDENCE/cases" "$RUN/host"
H="$RUN/host"
cli start system start --timeout 120

# The journey (docs/journeys.md, "Disposable CI build").
mkdir -p "$H/src/lib"; printf 'alpha\n' >"$H/src/a.txt"; printf 'beta\n' >"$H/src/lib/b.txt"
head -c 300000 /dev/urandom >"$H/src/blob.bin"
: >"$H/done"
CI_SCRIPT='mkdir -p /work && while [ ! -d /work/in ]; do sleep 0.2; done
mkdir -p /work/out && cd /work/in && find . -type f | sort | while read -r f; do sha256sum "$f"; done >/work/out/inputs.sha256
cat /work/in/blob.bin /work/in/a.txt >/work/out/artifact.bin
printf "BIN\000\001\377\376\033[2Jend\n"; echo "build-log line" >&2
while [ ! -e /work/done ]; do sleep 0.2; done; exit 0'
kcase ci-run -- run --detach --json --image "$IMAGE" --timeout 300 -- /bin/sh -c "$CI_SCRIPT"
CI_VM="$(jfield "$EVIDENCE/cases/ci-run.out" vmId)"; CI_EXEC="$(jfield "$EVIDENCE/cases/ci-run.out" executionId)"
wait_running "$CI_VM" 300 || true
kcase ci-copy-in -- cp "$H/src" "$CI_VM:/work/in"
for _ in $(seq 100); do K exec "$CI_VM" -- /bin/sh -c 'test -f /work/out/artifact.bin' >/dev/null 2>&1 && break; sleep 0.3; done
kcase ci-copy-out -- cp "$CI_VM:/work/out" "$H/out"
kcase ci-done -- cp "$H/done" "$CI_VM:/work/done"
set +e
K attach --no-stdin --result-file "$EVIDENCE/cases/ci-attach.result.json" "$CI_EXEC" </dev/null \
  >"$EVIDENCE/cases/ci-attach.out" 2>"$EVIDENCE/cases/ci-attach.err"; echo $? >"$EVIDENCE/cases/ci-attach.exit"
set -e
( cd "$H/src" && find . -type f | sort | while read -r f; do shasum -a 256 "$f" | awk -v p="$f" '{print $1"  "p}'; done ) >"$EVIDENCE/cases/host-inputs.sha256"
cp "$H/out/inputs.sha256" "$EVIDENCE/cases/guest-inputs.sha256" 2>/dev/null || true
cat "$H/src/blob.bin" "$H/src/a.txt" | shasum -a 256 | awk '{print $1}' >"$EVIDENCE/cases/artifact-expected.sha256"
shasum -a 256 "$H/out/artifact.bin" 2>/dev/null | awk '{print $1}' >"$EVIDENCE/cases/artifact-copied.sha256" || true
gone "$CI_VM" && echo yes >"$EVIDENCE/cases/ci-gone" || echo no >"$EVIDENCE/cases/ci-gone"
echo "$CI_VM" >"$EVIDENCE/cases/ci-vm"

# The exit matrix.
kcase exit7 -- run --image "$IMAGE" -- /bin/sh -c 'echo seven; exit 7'
kcase signal -- run --image "$IMAGE" -- /bin/sh -c 'kill -TERM $$; sleep 5'
kcase timeout -- run --image "$IMAGE" --timeout 3 -- /bin/sh -c 'sleep 60'
# Ctrl-C on an attached run.
set +e
# The binary itself, not the K function: a backgrounded function is a subshell
# and the signal would never reach koala.
"$KOALA" --socket "$SOCK" run --image "$IMAGE" -- /bin/sh -c 'echo started; sleep 120' </dev/null >"$EVIDENCE/cases/ctrlc.out" 2>"$EVIDENCE/cases/ctrlc.err" &
RUN_PID=$!
for _ in $(seq 600); do grep -q started "$EVIDENCE/cases/ctrlc.out" 2>/dev/null && break; sleep 0.2; done
kill -INT "$RUN_PID"; wait "$RUN_PID"; echo $? >"$EVIDENCE/cases/ctrlc.exit"
set -e

# A manager SIGKILL while the primary runs: same execution, the workload's result.
kcase mgr-run -- run --detach --json --image "$IMAGE" -- /bin/sh -c 'for i in $(seq 1 30); do echo tick-$i; sleep 0.5; done; exit 4'
MGR_VM="$(jfield "$EVIDENCE/cases/mgr-run.out" vmId)"; MGR_EXEC="$(jfield "$EVIDENCE/cases/mgr-run.out" executionId)"
wait_running "$MGR_VM" 300 || true
sleep 3
launchctl kill SIGKILL "$JOB"; sleep 2
cli mgr-restart system start --timeout 120
kcase mgr-attach -- attach --no-stdin --result-file "$EVIDENCE/cases/mgr-attach.result.json" "$MGR_EXEC"
kcase mgr-inspect -- execution inspect --json "$MGR_EXEC"
gone "$MGR_VM" && echo yes >"$EVIDENCE/cases/mgr-gone" || echo no >"$EVIDENCE/cases/mgr-gone"
echo "$MGR_VM" >"$EVIDENCE/cases/mgr-vm"

# A worker SIGKILL while the primary runs: lost (125), still cleaned up.
kcase wk-run -- run --detach --json --image "$IMAGE" -- /bin/sh -c 'echo waiting; sleep 120'
WK_VM="$(jfield "$EVIDENCE/cases/wk-run.out" vmId)"; WK_EXEC="$(jfield "$EVIDENCE/cases/wk-run.out" executionId)"
WK_RUN="$(jfield "$EVIDENCE/cases/wk-run.out" runId)"
wait_running "$WK_VM" 300 || true
sleep 3
WORKER=""
for _ in $(seq 60); do WORKER="$(pgrep -f -- "--run-dir $RUN/rt/$WK_RUN" | head -1)"; [[ -n "$WORKER" ]] && break; sleep 0.5; done
echo "${WORKER:-none}" >"$EVIDENCE/cases/wk-worker.txt"
[[ -n "$WORKER" ]] && kill -9 "$WORKER"
kcase wk-attach -- attach --no-stdin --result-file "$EVIDENCE/cases/wk-attach.result.json" "$WK_EXEC"
kcase wk-inspect -- execution inspect --json "$WK_EXEC"
gone "$WK_VM" && echo yes >"$EVIDENCE/cases/wk-gone" || echo no >"$EVIDENCE/cases/wk-gone"
echo "$WK_VM" >"$EVIDENCE/cases/wk-vm"

kcase events -- events --json
kcase list-final -- list --json
cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
python3 "$SCRIPT_DIR/validate_w09b1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09B1_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
