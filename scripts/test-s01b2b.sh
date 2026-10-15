#!/bin/bash
# S01B2B: port publication on the production path with real lean guests
# under the launchd-installed manager: TCP/UDP through loopback, ::1 and LAN
# wildcard; an unlisted port; a fixed-port collision; inspect and audit; and
# release of every bind on stop, worker, helper and manager loss.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s01b2b/evidence/$STAMP"
BUILD="${KOALA_S01B2B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s01b2b-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s01b2b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s01b2b/swiftpm-module-cache"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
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
  --tag koala-s01b2b-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s01b2b-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-s01b2b-${TOKEN:0:8}" koala-s01b2b-guest-builder >/dev/null
docker cp "koala-s01b2b-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-s01b2b-${TOKEN:0:8}" >/dev/null
docker run --rm --platform linux/arm64 -v "$SCRIPT_DIR/fixtures:/src:ro" -v "$RUN:/out" koala-s01b2b-guest-builder \
  cc -static -O2 -Wall -Wextra -Werror -o /out/koala-udp-echo /src/koala-udp-echo.c >"$EVIDENCE/udp-echo-build.txt" 2>&1
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_EXTRAS="$RUN/koala-udp-echo" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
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
GUEST_SERVICES='/bin/busybox mkdir -p /tmp/w8080 /tmp/w8081 && echo pub-8080 >/tmp/w8080/index.html && echo hidden-8081 >/tmp/w8081/index.html && /bin/busybox httpd -p 8080 -h /tmp/w8080 && /bin/busybox httpd -p 8081 -h /tmp/w8081 && exec /run/koala-control/usr/local/bin/koala-udp-echo 9000'  # W01F: the control root
vm_doc() {  # NAME NETWORK_JSON: a service VM running the guest services
  python3 - "$RUN/$1.json" "$1" "$REGISTRY" "$2" "$GUEST_SERVICES" <<'PY'
import json, sys
path, name, registry, network, script = sys.argv[1:6]
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": name, "mode": "service", "profile": "lean",
    "image": {"kind": "oci", "reference": f"{registry}/tools/busybox:v1", "platform": "linux/arm64"},
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", script]},
    "network": json.loads(network)}}, open(path, "w"))
PY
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
listeners() {  # HELPER_PID: every listening TCP socket and bound UDP socket
  { lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN -Fn 2>/dev/null || true; lsof -nP -a -p "$1" -iUDP -Fn 2>/dev/null || true; } \
    | sed -n 's/^n//p' | sort
}
reach() {  # PHASE INSPECT_NAME: reach every published listener from the host
  python3 - "$EVIDENCE/cli/$2.out" "${HOST_LAN:-}" >"$EVIDENCE/reach-$1.json" <<'PY'
import json, socket, sys, time
inspect, lan = sys.argv[1], sys.argv[2]
def tcp(host, port):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    for _ in range(20):  # the guest services may still be starting
        try:
            with socket.socket(family, socket.SOCK_STREAM) as s:
                s.settimeout(3); s.connect((host, port))
                s.sendall(b"GET / HTTP/1.0\r\n\r\n"); data = b""
                while chunk := s.recv(4096): data += chunk
            if b"pub-8080" in data: return "pub-8080"
            last = data[-80:].decode(errors="replace")
        except OSError as error:
            last = str(error)
        time.sleep(0.5)
    return last
def udp(host, port):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    for _ in range(20):
        with socket.socket(family, socket.SOCK_DGRAM) as s:
            s.settimeout(1)
            try:
                s.sendto(b"ping", (host, port)); return s.recvfrom(2048)[0].decode(errors="replace")
            except OSError as error:
                last = str(error)
        time.sleep(0.5)
    return last
results = []
for entry in json.load(open(inspect))["network"]["published"]:
    host = entry["hostAddress"]
    if host == "0.0.0.0":
        host = lan or None
    if host is None:
        results.append({**entry, "target": None, "reply": "no-lan-address"}); continue
    reply = udp(host, entry["hostPort"]) if entry["protocol"] == "udp" else tcp(host, entry["hostPort"])
    results.append({**entry, "target": host, "reply": reply})
json.dump(results, sys.stdout, indent=2)
PY
}
release_check() {  # PHASE INSPECT_NAME: no listener remains and every bind succeeds
  python3 - "$EVIDENCE/cli/$2.out" >"$EVIDENCE/release-$1.json" <<'PY'
import json, socket, subprocess, sys
results = []
for entry in json.load(open(sys.argv[1]))["network"]["published"]:
    port, address, udp = entry["hostPort"], entry["hostAddress"], entry["protocol"] == "udp"
    flag = "-iUDP:%d" % port if udp else "-iTCP:%d" % port
    holders = subprocess.run(["lsof", "-nP", flag] + ([] if udp else ["-sTCP:LISTEN"]),
                             capture_output=True, text=True).stdout.strip()
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    s = socket.socket(family, socket.SOCK_DGRAM if udp else socket.SOCK_STREAM)
    if not udp:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)  # TIME_WAIT is not a listener
    try:
        s.bind((address, port)); bound = True
    except OSError as error:
        bound = str(error)
    s.close()
    results.append({**entry, "lsof": holders, "rebound": bound})
json.dump(results, sys.stdout, indent=2)
PY
}
vm_id() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])'; }
run_of() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"] or "")'; }
snapshot() {  # PHASE: inspect (JSON and human), the helper and its sockets
  sleep 2
  if [[ "$(state pub)" != Running ]]; then
    # Diagnose before failing: the primary's state, exit and output.
    echo "pub is not running in $1: $(state pub)" >&2
    local db="$RUN/roots/state/state.sqlite3" vm run
    vm="$(cat "$RUN/id-pub")"
    run="$(sqlite3 "$db" "SELECT id FROM runs WHERE vm_id='$vm' ORDER BY started_at DESC LIMIT 1")"
    sqlite3 -header "$db" "SELECT id, kind, state, reason, exit_code, signal FROM executions WHERE run_id='$run'" \
      >"$EVIDENCE/not-running-$1.txt" 2>&1 || true
    sqlite3 "$db" "SELECT termination_evidence FROM runs WHERE id='$run'" >>"$EVIDENCE/not-running-$1.txt" 2>&1 || true
    for execution in $(sqlite3 "$db" "SELECT id FROM executions WHERE run_id='$run'"); do
      "$KOALA" --socket "$SOCK" logs "$vm" --run "$run" --execution "$execution" >>"$EVIDENCE/not-running-$1.txt" 2>&1 || true
    done
    "$KOALA" --socket "$SOCK" logs "$vm" --serial --run "$run" >"$EVIDENCE/serial-$1.log" 2>&1 || true
    exit 1
  fi
  cli "inspect-$1" --json inspect pub
  cli "inspect-$1-human" inspect pub
  helpers >"$EVIDENCE/helpers-$1.txt"
  local helper; helper="$(tr -d ' ' <"$EVIDENCE/helpers-$1.txt")"
  if [[ -n "$helper" ]]; then
    listeners "$helper" >"$EVIDENCE/listeners-$1.txt"
    lsof -nP -p "$helper" >"$EVIDENCE/lsof-helper-$1.txt" 2>&1 || true
  fi
  python3 - "$EVIDENCE/cli/inspect-$1.out" >"$EVIDENCE/port-owners-$1.txt" <<'PY' || true
import json, subprocess, sys
for e in json.load(open(sys.argv[1]))["network"]["published"]:
    flag = ("-iUDP:%d" if e["protocol"] == "udp" else "-iTCP:%d") % e["hostPort"]
    print(f"== {e['protocol']} {e['hostAddress']}:{e['hostPort']}")
    print(subprocess.run(["lsof", "-nP", flag], capture_output=True, text=True).stdout)
PY
}

cli start system start --timeout 120
HOST_LAN="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
echo "${HOST_LAN:-none}" >"$EVIDENCE/host-lan.txt"
FIXED="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
echo "$FIXED" >"$EVIDENCE/fixed-port.txt"
PUBLISH="[{\"protocol\":\"tcp\",\"hostPort\":0,\"guestPort\":8080},
 {\"protocol\":\"tcp\",\"hostPort\":$FIXED,\"guestPort\":8080},
 {\"protocol\":\"tcp\",\"hostAddress\":\"::1\",\"hostPort\":0,\"guestPort\":8080},
 {\"protocol\":\"tcp\",\"scope\":\"lan\",\"hostAddress\":\"0.0.0.0\",\"hostPort\":0,\"guestPort\":8080},
 {\"protocol\":\"udp\",\"hostPort\":0,\"guestPort\":9000}]"
vm_doc pub "{\"internet\":false,\"publish\":$PUBLISH}"
cli create-pub create -f "$RUN/pub.json" --wait
vm_id pub >"$RUN/id-pub"
cli inspect-stopped --json inspect pub

# Phase 1 (stop): the matrix while running, the collision, then stop.
cli start-1 start pub --wait --timeout 300
snapshot running-1
reach running-1 inspect-running-1
pgrep -f -- "$MANAGER --config" >"$EVIDENCE/manager-pid.txt" || true
ps -o pid,ppid,command -p "$(tr -d ' ' <"$EVIDENCE/helpers-running-1.txt")" >"$EVIDENCE/helper-ps.txt" 2>&1 || true
BB=/bin/busybox
probe pub-gateway pub "$BB wget -q -O- -T 5 http://192.168.127.1:8080/"
probe pub-public-dns pub "$BB nslookup example.com 192.168.127.1"
probe pub-unlisted-local pub "$BB wget -q -O- -T 5 http://127.0.0.1:8081/ | $BB grep -qx hidden-8081"
RUN1="$(run_of pub)"
find "$RUN/rt/$RUN1" -maxdepth 1 -name '*.sb' -exec cp {} "$EVIDENCE/sandbox-pub.sb" \;

# AC2: a fixed-port collision fails start before any worker exists.
vm_doc pub-collide "{\"internet\":false,\"publish\":[{\"protocol\":\"tcp\",\"hostPort\":0,\"guestPort\":8080},{\"protocol\":\"tcp\",\"hostPort\":$FIXED,\"guestPort\":8080}]}"
cli create-collide create -f "$RUN/pub-collide.json" --wait
cli start-collide start pub-collide --wait --timeout 300
cli inspect-collide --json inspect pub-collide
COLLIDE_ID="$(jf "$EVIDENCE/cli/inspect-collide.out" '["id"]')"
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-after-collide.txt" || true
helpers >"$EVIDENCE/helpers-after-collide.txt"
cli inspect-after-collide --json inspect pub
reach after-collide inspect-after-collide

cli stop-1 stop pub --wait --timeout 300
sleep 1
release_check stop inspect-running-1
cli inspect-stopped-1 --json inspect pub
helpers >"$EVIDENCE/helpers-after-stop.txt"

# Phase 2: worker SIGKILL.
cli start-2 start pub --wait --timeout 300
snapshot running-2
reach running-2 inspect-running-2
pkill -9 -f -- "--run-dir $RUN/rt/$(run_of pub)" || true
wait_state pub Failed 30 || true
sleep 3
release_check worker inspect-running-2
cli inspect-after-worker --json inspect pub
helpers >"$EVIDENCE/helpers-after-worker.txt"

# Phase 3: helper SIGKILL (Degraded; the session closes).
cli start-3 start pub --wait --timeout 300
snapshot running-3
reach running-3 inspect-running-3
kill -9 "$(tr -d ' ' <"$EVIDENCE/helpers-running-3.txt")"
wait_state pub Degraded 30 || true
sleep 1
release_check helper inspect-running-3
cli inspect-after-helper --json inspect pub
cli inspect-after-helper-human inspect pub
cli stop-3 stop pub --wait --timeout 300

# Phase 4: manager SIGKILL; helpers end on lifecycle EOF. Since C09F1 the
# restarted manager rebuilds a running VM's session: it keeps Running, and
# its listeners serve again (S01F found this phase still expected Degraded).
cli start-4 start pub --wait --timeout 300
snapshot running-4
reach running-4 inspect-running-4
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events-before-manager-kill.raw"
launchctl kill SIGKILL "$JOB"
sleep 3
helpers >"$EVIDENCE/helpers-after-manager-kill.txt"
release_check manager inspect-running-4
cli restart system start --timeout 120
for _ in $(seq 120); do  # the rebuilt session: Running, attached, publishing
  "$KOALA" --socket "$SOCK" inspect --json pub 2>/dev/null | python3 -c 'import json, sys
j = json.load(sys.stdin); sys.exit(0 if j["observedState"] == "Running" and j["network"]["attached"] and j["network"]["published"] else 1)' && break
  sleep 0.5
done
helpers >"$EVIDENCE/helpers-after-recovery.txt"
cli inspect-after-manager --json inspect pub
reach after-manager inspect-after-manager
cli stop-4 stop pub --wait --timeout 300

curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw"
cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
sleep 1
helpers >"$EVIDENCE/helpers-final.txt"
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/state-final.sqlite3'"
sqlite3 "$EVIDENCE/state-final.sqlite3" "PRAGMA journal_mode=DELETE" >/dev/null
echo "$COLLIDE_ID" >"$EVIDENCE/collide-id.txt"

python3 "$SCRIPT_DIR/validate_s01b2b.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_S01B2B_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
