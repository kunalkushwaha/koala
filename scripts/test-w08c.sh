#!/bin/bash
# W08C: noisy real lean and full guests against the launchd-installed
# manager: quotas, stalled and fast followers, a manager kill during
# ingestion, a worker kill after its result, disposable deletion, a real
# elapsed expiry boundary, SSE correlation and canary scans.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w08c/evidence/$STAMP"
BUILD="${KOALA_W08C_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w08c-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/samples" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w08c/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w08c/swiftpm-module-cache"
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
  --tag koala-w08c-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w08c-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w08c-${TOKEN:0:8}" koala-w08c-guest-builder >/dev/null
docker cp "koala-w08c-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-w08c-${TOKEN:0:8}" >/dev/null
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

# The test installation (R02 owns real installation).
CANARY="KOALA_HOST_SECRET=$(uuidgen)-$(uuidgen)"
printf '%s' "$CANARY" >"$RUN/host-canary.secret"
python3 - "$RUN/manager.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
# The three runs retain about 3.7 MB at their per-run bounds, so the 3 MiB
# total is crossed too. (totalMiB must exceed perRunMiB: a live run is
# never evicted, so at total == per-run its own output hits the quota.)
config["logs"] = {"perRunMiB": 2, "totalMiB": 3, "completedRetentionHours": 1}
json.dump(config, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" "$CANARY" <<'PY'
import plistlib, sys
plist, manager, config, log, canary = sys.argv[1:6]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log,
                   "EnvironmentVariables": {"KOALA_TEST_HOST_CANARY": canary}}, handle)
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

cli start system start --timeout 120

# 1. The lean noisy job, over the per-run budget.
JOB_SCRIPT='i=0; while [ $i -lt 60000 ]; do printf "L%06d \033[2J\001\377GUEST-CANARY-%06d abcdefghijklmnopqrstuvwxyz0123456789\n" $i $i; i=$((i+1)); [ $((i % 500)) -eq 0 ] && sleep 0.1; done; i=0; while [ $i -lt 2000 ]; do printf "E%06d \033]0;title\007\n" $i >&2; i=$((i+1)); done'
call job POST /v1/jobs "{\"name\":\"noisy-job\",\"mode\":\"job\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"$REGISTRY/tools/busybox:v1\",\"platform\":\"linux/arm64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024},\"process\":{\"arguments\":[\"/bin/sh\",\"-c\",$(quote "$JOB_SCRIPT")]}}"
wait_op job-op "$(jf "$EVIDENCE/api/job.json" '["operationId"]')"
JOB_VM="$(jf "$EVIDENCE/api/job-op.json" '["result"]["vmId"]')"
JOB_RUN="$(jf "$EVIDENCE/api/job-op.json" '["result"]["runId"]')"
JOB_EXEC="$(jf "$EVIDENCE/api/job-op.json" '["result"]["executionId"]')"
JOB_DONE="$(date +%s)"
sleep 2
call job-exec GET "/v1/executions/$JOB_EXEC"
call job-vm GET "/v1/vms/$JOB_VM"
ls "$RUN/roots/storage/vms/$JOB_VM" >"$EVIDENCE/job-storage-after.txt" 2>&1 || true
call job-logs GET "/v1/vms/$JOB_VM/logs?runId=$JOB_RUN&executionId=$JOB_EXEC&limitBytes=4194304"
script -q "$EVIDENCE/cli/job-logs-tty.raw" "$KOALA" --socket "$SOCK" logs "$JOB_VM" --run "$JOB_RUN" --execution "$JOB_EXEC" >/dev/null 2>&1 || true

# 2. A noisy full VM and an unrelated quiet lean VM.
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"noisy-full","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}}' >"$RUN/full.json"
cli create-full create -f "$RUN/full.json" --wait
cli start-full start noisy-full --wait --timeout 900
cli create-lean create quiet-lean --image "$REGISTRY/tools/busybox:v1" --profile lean --cpus 1 --memory 512 --disk 1024 --wait --timeout 300
cli start-lean start quiet-lean --wait --timeout 300
cli inspect-full --json inspect noisy-full
cli inspect-lean --json inspect quiet-lean
FULL="$(jf "$EVIDENCE/cli/inspect-full.out" '["id"]')"; FULL_RUN="$(jf "$EVIDENCE/cli/inspect-full.out" '["currentRunId"]')"
LEAN="$(jf "$EVIDENCE/cli/inspect-lean.out" '["id"]')"; LEAN_RUN="$(jf "$EVIDENCE/cli/inspect-lean.out" '["currentRunId"]')"
# The quiet VM writes about 1 MB once, so the live runs plus the completed
# job (about 4 MB at their per-run bounds) cross the 3 MiB total budget with
# margin; only the completed job is eligible for that eviction.
FILL='i=0; while [ $i -lt 16000 ]; do printf "Q%06d quiet-fill abcdefghijklmnopqrstuvwxyz0123456789ABCD\n" $i; i=$((i+1)); [ $((i % 500)) -eq 0 ] && sleep 0.1; done'
exec_in lean-fill "$LEAN" "$LEAN_RUN" "$FILL"
wait_exec lean-fill-result "$(jf "$EVIDENCE/api/lean-fill.json" '["executionId"]')"

# Samplers: manager RSS/FDs, spool size, API latency, and an unrelated VM's exec latency.
python3 - "$SOCK" "$LEAN" "$LEAN_RUN" "$RUN/roots/state/logs" "$EVIDENCE/samples" "$MANAGER" <<'PY' &
import json, os, socket, subprocess, sys, time
sock, vm, run, logs, out, manager = sys.argv[1:7]
def request(method, path, body=None):
    s = socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(sock)
    data = body.encode() if body else b""
    head = f"{method} {path} HTTP/1.1\r\nHost: koala\r\nConnection: close\r\n"
    if body: head += f"Content-Type: application/json\r\nContent-Length: {len(data)}\r\n"
    s.sendall(head.encode() + b"\r\n" + data)
    raw = b""
    while chunk := s.recv(65536): raw += chunk
    s.close()
    head, _, payload = raw.partition(b"\r\n\r\n")
    return int(head.split()[1]), payload
samples = []
stop = os.path.join(out, "stop")
while not os.path.exists(stop):
    sample = {"t": time.time()}
    pids = subprocess.run(["pgrep", "-f", f"{manager} --config"], capture_output=True, text=True).stdout.split()
    if pids:
        pid = pids[0]
        sample["rssKB"] = int(subprocess.run(["ps", "-o", "rss=", "-p", pid], capture_output=True, text=True).stdout.strip() or 0)
        sample["fds"] = len(subprocess.run(["lsof", "-p", pid], capture_output=True, text=True).stdout.splitlines())
    sample["spoolBytes"] = sum(os.path.getsize(os.path.join(logs, f)) for f in os.listdir(logs)) if os.path.isdir(logs) else 0
    try:
        t = time.time(); status, _ = request("GET", "/v1/system"); sample["systemSeconds"] = time.time() - t
        t = time.time()
        status, payload = request("POST", f"/v1/vms/{vm}/executions",
                                  json.dumps({"runId": run, "arguments": ["/bin/sh", "-c", "true"], "timeoutSeconds": 30}))
        sample["quietExecStatus"] = status
        if status == 202:
            execution = json.loads(payload)["executionId"]
            for _ in range(200):
                status, payload = request("GET", f"/v1/executions/{execution}")
                state = json.loads(payload).get("state")
                if state in ("completed", "failed"): break
                time.sleep(0.05)
            sample["quietExecSeconds"] = time.time() - t
            sample["quietExecState"] = state
    except Exception as error:
        sample["error"] = str(error)
    samples.append(sample)
    time.sleep(1)
json.dump(samples, open(os.path.join(out, "samples.json"), "w"))
PY
SAMPLER=$!

BURST='i=0; while [ $i -lt 28000 ]; do printf "B%06d \033[1m\377 abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ\n" $i; i=$((i+1)); done'
exec_in burst "$FULL" "$FULL_RUN" "$BURST"
BURST_EXEC="$(jf "$EVIDENCE/api/burst.json" '["executionId"]')"
FQ="runId=$FULL_RUN&executionId=$BURST_EXEC"
curl -sN --unix-socket "$SOCK" "http://koala/v1/vms/$FULL/logs?$FQ&follow=true" >"$EVIDENCE/burst-fast.ndjson" 2>/dev/null &
FAST=$!
python3 - "$SOCK" "$FULL" "$FQ" "$EVIDENCE/burst-stalled.json" <<'PY' &
import json, socket, sys, time
sock, vm, query, out = sys.argv[1:5]
s = socket.socket(socket.AF_UNIX); s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096); s.connect(sock)
s.sendall(f"GET /v1/vms/{vm}/logs?{query}&follow=true HTTP/1.1\r\nHost: koala\r\n\r\n".encode())
time.sleep(45)
s.settimeout(5); received, closed = 0, False
try:
    while True:
        chunk = s.recv(1 << 20)
        if not chunk: closed = True; break
        received += len(chunk)
except socket.timeout: pass
json.dump({"closed": closed, "receivedAfterStall": received}, open(out, "w"))
PY
STALLED=$!
wait_exec burst-result "$BURST_EXEC"
wait "$FAST" || true

# 3. A manager SIGKILL during ingestion of a slow exec.
SLOW='i=0; while [ $i -lt 150 ]; do printf "S%04d \033[7mrev\033[0m\n" $i; sleep 0.05; i=$((i+1)); done'
exec_in slow "$FULL" "$FULL_RUN" "$SLOW"
SLOW_EXEC="$(jf "$EVIDENCE/api/slow.json" '["executionId"]')"
sleep 3
launchctl kill SIGKILL "$JOB"
sleep 2
cli restart system start --timeout 120
wait_exec slow-result "$SLOW_EXEC"
wait "$STALLED" || true
sleep 3

# 4. Kill the full VM's worker after its results.
pgrep -f -- "--run-dir $RUN/rt/$FULL_RUN" >"$EVIDENCE/full-worker.txt" || true
WORKER=""
for _ in $(seq 60); do
  WORKER="$(pgrep -f -- "--run-dir $RUN/rt/$FULL_RUN" | head -1)"; [[ -n "$WORKER" ]] && break; sleep 0.5
done
kill -9 "$WORKER" 2>/dev/null || true
for _ in $(seq 120); do
  cli inspect-full-after --json inspect noisy-full
  [[ "$(jf "$EVIDENCE/cli/inspect-full-after.out" '["observedState"]' 2>/dev/null)" == Failed ]] && break
  sleep 1
done
touch "$EVIDENCE/samples/stop"; wait "$SAMPLER" || true
call burst-after GET "/v1/executions/$BURST_EXEC"
call slow-after GET "/v1/executions/$SLOW_EXEC"
python3 - "$SOCK" "$FULL" "$FULL_RUN" "$BURST_EXEC" "$SLOW_EXEC" "$EVIDENCE/full-pages.json" <<'PY'
import json, socket, sys, urllib.parse
sock, vm, run, burst, slow, out = sys.argv[1:7]
def get(q):
    s = socket.socket(socket.AF_UNIX); s.connect(sock)
    s.sendall(f"GET /v1/vms/{vm}/logs?{q} HTTP/1.1\r\nHost: koala\r\nConnection: close\r\n\r\n".encode())
    data = b""
    while chunk := s.recv(65536): data += chunk
    head, body = data.split(b"\r\n\r\n", 1)
    return int(head.split()[1]), json.loads(body)
result = {}
for name, execution in [("burst", burst), ("slow", slow)]:
    pages, cursor = [], None
    while True:
        q = f"runId={run}&executionId={execution}&limitBytes=4194304" + (f"&cursor={urllib.parse.quote(cursor)}" if cursor else "")
        status, page = get(q)
        pages.append({"status": status, "page": page})
        if status != 200 or not page["entries"]: break
        cursor = page["cursor"]
    result[name] = pages
json.dump(result, open(out, "w"))
PY
cli logs-slow-pipe logs noisy-full --run "$FULL_RUN" --execution "$SLOW_EXEC"

# 5. Spool inventory at this point (budgets).
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/state-mid.sqlite3'"
sqlite3 "$EVIDENCE/state-mid.sqlite3" 'PRAGMA journal_mode=DELETE;' >/dev/null
cp -R "$RUN/roots/state/logs" "$EVIDENCE/logs-mid"

# 6. The real elapsed expiry boundary: one hour after the job, plus a prune.
# The job's logs expire after completed retention (1 h); its audit events
# follow audit.retentionDays (W08D1, MAC04), so they are still served after.
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events-before-expiry.raw"
# KOALA_W08C_FAST=1 (iteration only) skips the hour; the full mode is the
# task's evidence.
call job-logs-before-expiry GET "/v1/vms/$JOB_VM/logs?runId=$JOB_RUN&executionId=$JOB_EXEC&limitBytes=1"
if [[ -n "${KOALA_W08C_FAST:-}" ]]; then
  echo "fast mode: the real expiry boundary was not exercised" >"$EVIDENCE/expiry-skipped.txt"
else
  REMAINING=$(( JOB_DONE + 3600 + 75 - $(date +%s) ))
  [[ $REMAINING -gt 0 ]] && sleep "$REMAINING"
  for _ in $(seq 40); do
    call job-logs-expired GET "/v1/vms/$JOB_VM/logs?runId=$JOB_RUN&executionId=$JOB_EXEC"
    [[ "$(cat "$EVIDENCE/api/job-logs-expired.status")" == 410 ]] && break
    sleep 5
  done
  call job-exec-after-expiry GET "/v1/executions/$JOB_EXEC"
  date +%s >"$EVIDENCE/expiry-checked-at.txt"; echo "$JOB_DONE" >"$EVIDENCE/job-done-at.txt"
fi

# 7. SSE correlation.
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw"

cli rm-full rm noisy-full --wait --timeout 300
# The quiet VM idled through the expiry wait: record its state and worker
# before stopping it (a lost worker shows as Failed through the liveness check).
cli inspect-lean-before-stop --json inspect quiet-lean
pgrep -f -- "--run-dir $RUN/rt/$LEAN_RUN" >"$EVIDENCE/lean-worker-before-stop.txt" || true
cli stop-lean stop quiet-lean --wait --timeout 300
cli rm-lean rm quiet-lean --wait --timeout 300
cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
sleep 1
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/state-final.sqlite3'"
cp -R "$RUN/roots/state/logs" "$EVIDENCE/logs-final"
cat "$RUN/roots/state/state.sqlite3" "$RUN/roots/state/state.sqlite3-wal" >"$EVIDENCE/state-raw.bin" 2>/dev/null || true
printf '%s' "$JOB_SCRIPT" >"$EVIDENCE/job-script.txt"
echo "$JOB_VM $JOB_RUN $JOB_EXEC $FULL $FULL_RUN $BURST_EXEC $SLOW_EXEC $LEAN" >"$EVIDENCE/ids.txt"
# The canary file sits outside the evidence; the validator receives it here.
cp "$RUN/host-canary.secret" "$RUN/canary-for-validator"

python3 "$SCRIPT_DIR/validate_w08c.py" "$EVIDENCE" "$RUN/canary-for-validator" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"; [[ -n "${KOALA_W08C_QUICK:-}${KOALA_W08C_FAST:-}" ]] && exit 0
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w08c.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w08c/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w08c.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3' ! -name '*.seg' ! -name 'state-raw.bin' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
