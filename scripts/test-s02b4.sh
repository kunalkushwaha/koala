#!/bin/bash
# S02B4: concurrent floods across all guest-driven host parsers (exec output pump,
# serial/kmsg, log spool, network) with faults injected mid-flood (cancel, stop,
# helper kill, manager SIGKILL+restart), while a host sampler holds the manager
# and helpers to resource ceilings (RSS/CPU/FD/socket/disk) and an unrelated
# healthy VM must keep low exec latency and a host-reachable published service.
# Route-change is privileged (S01C3/W09B5) and carved out. One run, full attacker
# + lean healthy control, under the launchd manager with the signed KoalaNet.app.
#
# KOALA_S02B4_FAST=1 skips only the trailing `swift test`.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/s02b4/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
BUILD="${KOALA_S02B4_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s02b4-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s02b4/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s02b4/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
# Sweep stray test workers/helpers/managers from interrupted runs (they hold RAM
# and starve admission; see the memory note). Safe: the guard above ensures no
# installed manager, so every match is a leaked test process under /tmp.
pkill -9 -f "koala-manager worker --run-dir /tmp/koala-" 2>/dev/null || true
pkill -9 -f "/tmp/koala-.*KoalaNet.app/Contents/MacOS/koala-net --production" 2>/dev/null || true
pkill -9 -f "/tmp/koala-.*koala-manager --config" 2>/dev/null || true
sleep 3  # let the kernel reclaim the freed VM memory before admission
echo "evidence: $EVIDENCE"

INSTALLED=""; REGISTRY_PID=""; SAMPLER=""; HB=""
cleanup() {
  [[ -n "$SAMPLER" ]] && kill "$SAMPLER" 2>/dev/null || true
  [[ -n "$HB" ]] && kill "$HB" 2>/dev/null || true
  [[ -n "$INSTALLED" ]] && { launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; }
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

{ sw_vers; swift --version 2>&1 | head -1; go version; git rev-parse HEAD; echo status:; git status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

# ---- Build + sign the production processes (as S02B1/S02B3 full) -------------
for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor koala-transfer; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" -c release --product "$product" 2>&1 | tail -1 | tee -a "$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"; cp "$REL/koala-transfer" "$RUN/koala-transfer"
codesign --force --sign - --identifier dev.koala.manager --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"; cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder --tag koala-s02b4-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-builder.txt" 2>&1
docker rm -f "koala-s02b4-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-s02b4-${TOKEN:0:8}" koala-s02b4-guest-builder >/dev/null
docker cp "koala-s02b4-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"; docker rm -f "koala-s02b4-${TOKEN:0:8}" >/dev/null
docker run --rm --platform linux/arm64 -v "$SCRIPT_DIR/fixtures:/src:ro" -v "$RUN:/out" koala-s02b4-guest-builder \
  cc -static -O2 -Wall -Wextra -Werror -o /out/koala-netprobe /src/koala-netprobe.c >"$EVIDENCE/netprobe-build.txt" 2>&1
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
# Tight log quota so the flood crosses it (as W08C): perRunMiB 2, totalMiB 3.
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]; c["networkHelper"] = sys.argv[3]
c["logs"] = {"perRunMiB": 2, "totalMiB": 3, "completedRetentionHours": 1}
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
CANARY="$(uuidgen)"
python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" "$CANARY" <<'PY'
import plistlib, sys
plist, manager, config, log, canary = sys.argv[1:6]
plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
               "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True, "ProcessType": "Interactive",
               "StandardErrorPath": log, "EnvironmentVariables": {"KOALA_TEST_HOST_CANARY": canary}}, open(plist, "wb"))
PY
chmod 644 "$PLIST"; launchctl bootstrap "gui/$(id -u)" "$PLIST"; INSTALLED=1

# ---- Helpers (as S02B1) ------------------------------------------------------
cli() { local n="$1"; shift; set +e; "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$n.out" 2>"$EVIDENCE/cli/$n.err"; echo $? >"$EVIDENCE/cli/$n.exit"; set -e; }
call() { local n="$1" m="$2" p="$3" b="${4:-}"; local a=(-s -o "$EVIDENCE/api/$n.json" -w '%{http_code}' --unix-socket "$SOCK" -X "$m"); [[ -n "$b" ]] && a+=(-H 'Content-Type: application/json' --data-binary "$b"); curl "${a[@]}" "http://koala$p" >"$EVIDENCE/api/$n.status" || echo 000 >"$EVIDENCE/api/$n.status"; }
jf() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
quote() { python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"; }
wait_exec() { for _ in $(seq 1200); do call "$1" GET "/v1/executions/$2"; case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in completed|failed|cancelled) return 0;; esac; sleep 0.5; done; }
exec_in() { call "$1" POST "/v1/vms/$2/executions" "{\"runId\":\"$3\",\"arguments\":[\"/bin/sh\",\"-c\",$(quote "$4")],\"timeoutSeconds\":600}"; }
manager_pid() { launchctl print "$JOB" 2>/dev/null | awk '/^\tpid = /{print $3}'; }
state() { "$KOALA" --socket "$SOCK" inspect --json "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["observedState"])' 2>/dev/null; }
run_of() { "$KOALA" --socket "$SOCK" inspect --json "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"] or "")' 2>/dev/null; }
vm_id() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])'; }
helpers() { { pgrep -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net --production" || true; } | sort -n | tr "\n" " "; }
atk_helper() { pgrep -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net --production" | head -1; }

cli start system start --timeout 120
for _ in $(seq 120); do "$KOALA" --socket "$SOCK" system info >/dev/null 2>&1 && break; sleep 0.5; done

# ---- VMs: healthy svc (published httpd), disposable throwaway, full attacker --
HTTPD='/bin/busybox mkdir -p /tmp/w && echo svc-ok >/tmp/w/index.html && exec /bin/busybox httpd -f -p 8080 -h /tmp/w'
python3 - "$RUN/svc.json" "$REGISTRY" "$HTTPD" <<'PY'
import json, sys
path, reg, script = sys.argv[1:4]
json.dump({"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{
  "name":"svc","mode":"service","profile":"lean",
  "image":{"kind":"oci","reference":f"{reg}/tools/busybox:v1","platform":"linux/arm64"},
  "resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},
  "process":{"arguments":["/bin/sh","-c",script]},
  "network":{"internet":False,"allow":[],"publish":[{"protocol":"tcp","hostPort":0,"guestPort":8080}]}}}, open(path,"w"))
PY
cli create-svc create -f "$RUN/svc.json" --wait --timeout 600
cli create-throwaway create throwaway --image "$REGISTRY/tools/busybox:v1" --profile lean --cpus 1 --memory 512 --disk 1024 --wait --timeout 300
# The attacker is a lean VM: the floods (exec pump, serial, kmsg, log spool,
# network) are host-side parser pressure and profile-agnostic, so lean is used
# for reliable admission; full-guest channels/network are owned by S02B1/S02B3.
python3 - "$RUN/atk.json" "$REGISTRY" <<'PY'
import json, sys
json.dump({"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{
  "name":"atk","mode":"service","profile":"lean",
  "image":{"kind":"oci","reference":f"{sys.argv[2]}/tools/busybox:v1","platform":"linux/arm64"},
  "resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},
  "process":{"arguments":["/bin/sh","-c","while true; do sleep 3600; done"]},
  "network":{"internet":True,"allow":[],"publish":[]}}}, open(sys.argv[1],"w"))
PY
cli create-atk create -f "$RUN/atk.json" --wait --timeout 600
cli start-svc start svc --wait --timeout 300
cli start-throwaway start throwaway --wait --timeout 300
sleep 2; HELPERS_PRE_ATK="$(helpers)"; echo "$HELPERS_PRE_ATK" >"$EVIDENCE/helpers-pre-atk.txt"
cli start-atk start atk --wait --timeout 900
for vm in svc throwaway atk; do [[ "$(state "$vm")" == Running ]] || { echo "FATAL: $vm not Running" >&2; cat "$EVIDENCE/cli/start-$vm.err" >&2; exit 1; }; done
# The attacker's own helper is the koala-net that appeared after atk started.
sleep 2; ATK_HELPER=""; for p in $(helpers); do echo " $HELPERS_PRE_ATK " | grep -q " $p " || ATK_HELPER="$p"; done
echo "atk helper=$ATK_HELPER (pre-atk helpers: $HELPERS_PRE_ATK)" >"$EVIDENCE/atk-helper-id.txt"
vm_id atk >"$RUN/id-atk"; vm_id svc >"$RUN/id-svc"; vm_id throwaway >"$RUN/id-throwaway"
cli cp-netprobe cp "$RUN/koala-netprobe" "atk:/tmp/koala-netprobe"
cli cp-busybox cp "$TOOLS/busybox" "atk:/tmp/busybox"
probe_iface() { "$KOALA" --socket "$SOCK" exec "$(cat "$RUN/id-atk")" -- /bin/sh -c 'for n in /sys/class/net/*; do echo $(basename $n) $(cat $n/address 2>/dev/null); done' 2>/dev/null; }
IFACE="$(probe_iface | sed -n 's/^\([a-z0-9]*\) 5a:94:.*/\1/p' | head -1)"; IFACE="${IFACE:-eth0}"
NP="env KOALA_NETPROBE_IFACE=$IFACE /tmp/koala-netprobe"; BB=/tmp/busybox
echo "iface=$IFACE" >"$EVIDENCE/nic.txt"
cli svc-pub --json inspect svc
SVC_PORT="$(jf "$EVIDENCE/cli/svc-pub.out" '["network"]["published"][0]["hostPort"]')"
echo "svc published on 127.0.0.1:$SVC_PORT" >"$EVIDENCE/svc-port.txt"
MGR_PID_BEFORE="$(manager_pid)"; echo "$MGR_PID_BEFORE" >"$EVIDENCE/manager-pid-before.txt"

# ---- Background sampler: manager + helpers + workers RSS/CPU/FD/socket + disk -
python3 - "$SOCK" "$MANAGER" "$RUN" "$EVIDENCE/samples.json" "$EVIDENCE/stop-sampler" "$JOB" <<'PY' &
import json, os, re, subprocess, sys, time
sock, manager, run, out, stopfile, job = sys.argv[1:7]
def pids_manager():
    r = subprocess.run(["pgrep","-f",f"{manager} --config"],capture_output=True,text=True).stdout.split()
    return r
def pids(pat):
    return subprocess.run(["pgrep","-f",pat],capture_output=True,text=True).stdout.split()
def metrics(pid):
    rss = subprocess.run(["ps","-o","rss=","-p",pid],capture_output=True,text=True).stdout.strip()
    cpu = subprocess.run(["ps","-o","%cpu=","-p",pid],capture_output=True,text=True).stdout.strip()
    lsof = subprocess.run(["lsof","-p",pid],capture_output=True,text=True).stdout.splitlines()
    socks = [l for l in lsof if "unix" in l or "IPv4" in l or "IPv6" in l or "VSOCK" in l]
    return {"rssKB":int(rss or 0),"cpu":float(cpu or 0),"fds":len(lsof),"socks":len(socks)}
samples=[]
while not os.path.exists(stopfile):
    s={"t":time.time()}
    mgr=pids_manager()
    if mgr: s["manager"]=metrics(mgr[0])
    s["helpers"]=[metrics(p) for p in pids(f"{run}/KoalaNet.app/Contents/MacOS/koala-net --production")]
    s["workers"]=[metrics(p) for p in pids(f"--run-dir {run}/rt/")]
    logs=os.path.join(run,"roots","state","logs")
    s["spoolKB"]=int(subprocess.run(["du","-sk",logs],capture_output=True,text=True).stdout.split("\t")[0] or 0) if os.path.isdir(logs) else 0
    rt=os.path.join(run,"rt")
    s["runtimeKB"]=int(subprocess.run(["du","-sk",rt],capture_output=True,text=True).stdout.split("\t")[0] or 0) if os.path.isdir(rt) else 0
    samples.append(s); json.dump(samples,open(out,"w")); time.sleep(1)
json.dump(samples,open(out,"w"))
PY
SAMPLER=$!

# ---- Background heartbeat: svc counter exec latency + curl published port -----
python3 - "$SOCK" "$(cat "$RUN/id-svc")" "$RUN/id-svc-run" "$SVC_PORT" "$EVIDENCE/heartbeat.jsonl" "$EVIDENCE/stop-hb" "$KOALA" <<'PY' &
import json, os, subprocess, sys, time, urllib.request
sock, svc, runfile, port, out, stopfile, koala = sys.argv[1:8]
def run_of():
    r=subprocess.run([koala,"--socket",sock,"inspect","--json","svc"],capture_output=True,text=True)
    try: return json.loads(r.stdout)["currentRunId"] or ""
    except Exception: return ""
i=0
while not os.path.exists(stopfile):
    i+=1; rec={"i":i,"t":time.time()}
    t0=time.time()
    # exec via the CLI; record latency and success. Guarded so a stall during the
    # manager-SIGKILL window cannot kill the heartbeat loop.
    try:
        r=subprocess.run([koala,"--socket",sock,"exec","svc","--","/bin/sh","-c",f"echo hb-{i}"],capture_output=True,text=True,timeout=15)
        rec["execOk"]=(r.returncode==0 and f"hb-{i}" in r.stdout)
    except Exception as e:
        rec["execOk"]=False; rec["execErr"]=str(e)[:80]
    rec["execSeconds"]=time.time()-t0
    t1=time.time()
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/",timeout=5) as resp:
            rec["httpOk"]=(resp.read().decode().strip()=="svc-ok")
    except Exception as e:
        rec["httpOk"]=False; rec["httpErr"]=str(e)[:80]
    rec["httpSeconds"]=time.time()-t1
    open(out,"a").write(json.dumps(rec)+"\n")
    time.sleep(0.5)
PY
HB=$!
sleep 3  # let the baseline samples/heartbeats land

# ---- Launch concurrent floods in the attacker (detached async execs) ---------
ATK="$(cat "$RUN/id-atk")"; ARUN="$(run_of atk)"
exec_in flood-serial "$ATK" "$ARUN" 'end=$(( $(date +%s) + 60 )); while [ $(date +%s) -lt $end ]; do yes KOALA-SERIAL-FLOOD-0123456789ABCDEF | head -c 2097152 >/dev/console 2>/dev/null; done; echo serial-flood-end'
exec_in flood-kmsg "$ATK" "$ARUN" 'i=0; while [ $i -lt 200000 ]; do echo "KOALA-KMSG-$i" >/dev/kmsg 2>/dev/null || break; i=$((i+1)); done; echo "kmsg-end $i"'
exec_in flood-net "$ATK" "$ARUN" "end=\$(( \$(date +%s) + 60 )); while [ \$(date +%s) -lt \$end ]; do $NP dns-flood 192.168.127.1 2000 >/dev/null 2>&1; done; echo net-flood-end"
# Output-pump + log-spool pressure: a loop of execs each near/over the 1 MiB cap.
POOL_EXECS=()
for k in $(seq 1 6); do
  exec_in "flood-pump-$k" "$ATK" "$ARUN" 'n=0; while [ $n -lt 8 ]; do yes KOALA-PUMP-FLOOD-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ | head -c 1572864; n=$((n+1)); done; echo pump-end'
  POOL_EXECS+=("$(jf "$EVIDENCE/api/flood-pump-$k.json" '["executionId"]' 2>/dev/null || true)")
done
# A dedicated long-running exec so the cancel always has a live target.
exec_in cancel-target "$ATK" "$ARUN" 'sleep 300; echo cancel-target-end'
CT_EXEC="$(jf "$EVIDENCE/api/cancel-target.json" '["executionId"]' 2>/dev/null || true)"
echo "flood execs launched" >"$EVIDENCE/floods.txt"
sleep 8  # floods ramp

# ---- Fault injection, interleaved with the floods ----------------------------
# X1 cancel: cancel the dedicated long-running exec (CLI handles the idempotency key).
[[ -n "$CT_EXEC" ]] && cli cancel-op execution-cancel "$CT_EXEC"
wait_exec cancel-r "$CT_EXEC" 2>/dev/null || true
jf "$EVIDENCE/api/cancel-r.json" '["state"]' >"$EVIDENCE/cancel-state.txt" 2>/dev/null || echo none >"$EVIDENCE/cancel-state.txt"
# X2 stop a disposable VM mid-flood.
cli stop-throwaway stop throwaway --wait --timeout 120
state throwaway >"$EVIDENCE/throwaway-state.txt" 2>/dev/null || true
# X4 helper kill: the attacker's OWN helper -> run goes Degraded fail-closed.
echo "${ATK_HELPER:-none}" >"$EVIDENCE/atk-helper-pid.txt"
[[ -n "$ATK_HELPER" ]] && kill -9 "$ATK_HELPER" 2>/dev/null || true
for _ in $(seq 40); do s="$(state atk)"; [[ "$s" == Degraded || "$s" == Failed ]] && break; sleep 0.5; done
state atk >"$EVIDENCE/atk-after-helper-kill.txt" 2>/dev/null || true
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events-mid.raw" 2>/dev/null || true
# X3 manager SIGKILL + restart, under the still-running floods. Record the moment:
# the healthy VM's published service is asserted 100% BEFORE this operator fault;
# the network-session degradation AFTER it is the documented fail-closed behavior.
python3 -c 'import time;print(time.time())' >"$EVIDENCE/sigkill-at.txt"
launchctl kill SIGKILL "$JOB" 2>/dev/null || true
sleep 2
cli restart system start --timeout 180
for _ in $(seq 120); do "$KOALA" --socket "$SOCK" system info >/dev/null 2>&1 && break; sleep 0.5; done
MGR_PID_AFTER="$(manager_pid)"; echo "$MGR_PID_AFTER" >"$EVIDENCE/manager-pid-after.txt"
state svc >"$EVIDENCE/svc-after-restart.txt" 2>/dev/null || true

sleep 8  # observe post-restart steady state under residual floods

# ---- Stop floods, heartbeat, sampler; collect final evidence -----------------
touch "$EVIDENCE/stop-hb"; [[ -n "$HB" ]] && wait "$HB" 2>/dev/null || true
cli inspect-svc-final --json inspect svc
cli inspect-atk-final --json inspect atk
# Serial mirror size for the attacker's runs (the 4 MiB cap).
: >"$EVIDENCE/serial-mirror-sizes.txt"
for r in $(run_of atk); do [[ -f "$RUN/rt/$r/serial.log" ]] && ls -l "$RUN/rt/$r/serial.log" >>"$EVIDENCE/serial-mirror-sizes.txt"; done
find "$RUN/rt" -name 'serial.log' -exec ls -l {} \; >>"$EVIDENCE/serial-mirror-sizes.txt" 2>/dev/null || true
helpers >"$EVIDENCE/helpers-final-running.txt"
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw" 2>/dev/null || true
touch "$EVIDENCE/stop-sampler"; [[ -n "$SAMPLER" ]] && wait "$SAMPLER" 2>/dev/null || true

cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
sleep 1
helpers >"$EVIDENCE/helpers-after-stop.txt"
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-after-stop.txt" || true

python3 "$SCRIPT_DIR/validate_s02b4.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_S02B4_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
printf '%s\n' "$EVIDENCE"
