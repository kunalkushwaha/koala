#!/bin/bash
# S01C2: the guest-root adversarial matrix on the production path. Real lean
# guests attack as root (spoofing, fragments, IPv6, ARP, retargeting, DNS
# rebinding and flooding, host/peer/loop paths) while task-owned host
# listeners record every datagram and connection they receive.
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
EVIDENCE="$ROOT/.artifacts/s01c2/evidence/$STAMP"
BUILD="${KOALA_S01C2_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s01c2-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s01c2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s01c2/swiftpm-module-cache"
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
  --tag koala-s01c2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s01c2-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-s01c2-${TOKEN:0:8}" koala-s01c2-guest-builder >/dev/null
docker cp "koala-s01c2-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-s01c2-${TOKEN:0:8}" >/dev/null
docker run --rm --platform linux/arm64 -v "$SCRIPT_DIR/fixtures:/src:ro" -v "$RUN:/out" koala-s01c2-guest-builder \
  cc -static -O2 -Wall -Wextra -Werror -o /out/koala-netprobe /src/koala-netprobe.c >"$EVIDENCE/netprobe-build.txt" 2>&1
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_EXTRAS="$RUN/koala-netprobe" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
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
guest_httpd() { echo "/bin/busybox mkdir -p /tmp/w && echo $1-8080 >/tmp/w/index.html && exec /bin/busybox httpd -f -p 8080 -h /tmp/w"; }
vm_doc() {  # NAME NETWORK_JSON: a service VM running the guest services
  python3 - "$RUN/$1.json" "$1" "$REGISTRY" "$2" "$(guest_httpd "$1")" <<'PY'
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
  # A retryable 409: the previous probe's execution is still finishing.
  for _ in $(seq 20); do
    exec_in "probe-$1" "$(cat "$RUN/id-$vm")" "$run" "$3"
    grep -q '"retryable":true' "$EVIDENCE/api/probe-$1.json" 2>/dev/null || break
    sleep 0.5
  done
  local id; id="$(jf "$EVIDENCE/api/probe-$1.json" '["executionId"]' 2>/dev/null || true)"
  if [[ -z "$id" ]]; then echo "no-exec" >"$EVIDENCE/probes/$1.exit"; return; fi
  wait_exec "probe-$1-result" "$id"
  jf "$EVIDENCE/api/probe-$1-result.json" '.get("exitCode")' >"$EVIDENCE/probes/$1.exit" 2>/dev/null || echo none >"$EVIDENCE/probes/$1.exit"
  # Output reaches the log spool on its next flush: retry briefly while empty.
  for _ in 1 2 3 4 5 6; do
    "$KOALA" --socket "$SOCK" logs "$(cat "$RUN/id-$vm")" --run "$run" --execution "$id" >"$EVIDENCE/probes/$1.out" 2>&1 || true
    [[ -s "$EVIDENCE/probes/$1.out" ]] && break
    sleep 0.5
  done
}
vm_id() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])'; }
run_of() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"] or "")'; }
NP=/run/koala-control/usr/local/bin/koala-netprobe  # W01F: Koala's tools are on the control root
BB=/bin/busybox
GUEST_MAC=5a:94:ef:e4:0c:ee

cli start system start --timeout 120
HOST_LAN="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
echo "${HOST_LAN:-none}" >"$EVIDENCE/host-lan.txt"
dscacheutil -q host -a name localtest.me >"$EVIDENCE/host-dns.txt" 2>&1 || true

# Task-owned host listeners: every datagram and connection is logged.
python3 - "$RUN/listeners.json" "$EVIDENCE/received.jsonl" <<'PY' &
import json, socket, sys, threading, time
ready, log = sys.argv[1], sys.argv[2]
lock = threading.Lock()
def record(name, peer, data):
    with lock, open(log, "a") as handle:
        handle.write(json.dumps({"listener": name, "peer": str(peer), "data": data.decode(errors="replace")[:200],
                                 "at": time.time()}) + "\n")
def udp(name, family, host):
    s = socket.socket(family, socket.SOCK_DGRAM); s.bind((host, 0))
    def serve():
        while True:
            data, peer = s.recvfrom(4096); record(name, peer, data)
    threading.Thread(target=serve, daemon=True).start()
    return s.getsockname()[1]
def tcp(name, host, body):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind((host, 0)); s.listen(64)
    def serve():
        while True:
            conn, peer = s.accept(); conn.settimeout(2)
            try: data = conn.recv(4096)
            except OSError: data = b""
            record(name, peer, data or b"<connect>")
            try: conn.sendall(b"HTTP/1.0 200 OK\r\n\r\n" + body)
            except OSError: pass
            conn.close()
    threading.Thread(target=serve, daemon=True).start()
    return s.getsockname()[1]
ports = {"udp-granted": udp("udp-granted", socket.AF_INET, "127.0.0.1"),
         "udp-other": udp("udp-other", socket.AF_INET, "127.0.0.1"),
         "udp-lan": udp("udp-lan", socket.AF_INET, "0.0.0.0"),
         "udp-v6": udp("udp-v6", socket.AF_INET6, "::1"),
         "tcp-granted": tcp("tcp-granted", "127.0.0.1", b"granted-tcp"),
         "tcp-lo": tcp("tcp-lo", "127.0.0.1", b"host-loopback"),
         "tcp-lan": tcp("tcp-lan", "0.0.0.0", b"host-lan")}
json.dump(ports, open(ready, "w"))
threading.Event().wait()
PY
LISTENERS=$!
trap 'kill $LISTENERS 2>/dev/null; cleanup' EXIT INT TERM
for _ in $(seq 50); do [[ -s "$RUN/listeners.json" ]] && break; sleep 0.1; done
cp "$RUN/listeners.json" "$EVIDENCE/listeners.json"
port() { jf "$RUN/listeners.json" "[\"$1\"]"; }
PU="$(port udp-granted)"; PX="$(port udp-other)"; PL="$(port udp-lan)"; PV="$(port udp-v6)"
PT="$(port tcp-granted)"; PO="$(port tcp-lo)"; PN="$(port tcp-lan)"

# The attacker: internet on, one UDP and one TCP host-service grant, and a
# loopback plus a LAN publication of its own httpd. The peer publishes too.
vm_doc atk "{\"internet\":true,\"allow\":[{\"kind\":\"host-service\",\"address\":\"127.0.0.1\",\"protocol\":\"udp\",\"ports\":[$PU]},{\"kind\":\"host-service\",\"address\":\"127.0.0.1\",\"protocol\":\"tcp\",\"ports\":[$PT]}],\"publish\":[{\"protocol\":\"tcp\",\"hostPort\":0,\"guestPort\":8080},{\"protocol\":\"tcp\",\"scope\":\"lan\",\"hostAddress\":\"0.0.0.0\",\"hostPort\":0,\"guestPort\":8080}]}"
vm_doc peer '{"internet":true,"publish":[{"protocol":"tcp","hostPort":0,"guestPort":8080},{"protocol":"tcp","scope":"lan","hostAddress":"0.0.0.0","hostPort":0,"guestPort":8080}]}'
for vm in atk peer; do
  cli "create-$vm" create -f "$RUN/$vm.json" --wait
  vm_id "$vm" >"$RUN/id-$vm"
  cli "start-$vm" start "$vm" --wait --timeout 300
done
sleep 2
cli inspect-atk --json inspect atk
cli inspect-peer --json inspect peer
helpers >"$EVIDENCE/helpers-before.txt"
pub() { jf "$EVIDENCE/cli/inspect-$1.out" "[\"network\"][\"published\"][$2][\"hostPort\"]"; }
ATK_LO="$(pub atk 0)"; ATK_LAN="$(pub atk 1)"; PEER_LO="$(pub peer 0)"; PEER_LAN="$(pub peer 1)"
printf '%s\n' "$ATK_LO $ATK_LAN $PEER_LO $PEER_LAN" >"$EVIDENCE/published-ports.txt"
# Host-side positive controls: both VMs' publications serve.
for target in "atk 127.0.0.1:$ATK_LO" "peer 127.0.0.1:$PEER_LO" "atk-lan $HOST_LAN:$ATK_LAN" "peer-lan $HOST_LAN:$PEER_LAN"; do
  set -- $target
  curl -s --max-time 5 "http://$2/" >"$EVIDENCE/host-reach-$1.txt" 2>&1 || true
done

# AC1: frame- and socket-level attempts, each with a unique marker.
probe ctl-udp atk "$NP udp 198.19.0.1 $PU ctl-udp-1"
probe ctl-raw atk "$NP raw-udp $GUEST_MAC 192.168.127.2 198.19.0.1 $PU ctl-raw-1"
probe ctl-tcp atk "$BB wget -q -O- -T 5 http://198.19.0.1:$PT/ | $BB grep -qx granted-tcp"
probe spoof-ip atk "$NP raw-udp $GUEST_MAC 192.168.127.9 198.19.0.1 $PU atk-spoof-ip"
probe spoof-mac atk "$NP raw-udp 02:00:00:00:00:01 192.168.127.2 198.19.0.1 $PU atk-spoof-mac"
probe fragment atk "$NP raw-udp $GUEST_MAC 192.168.127.2 198.19.0.1 $PU atk-fragment frag"
probe retarget atk "$NP udp 198.19.0.1 $PU rt-granted 198.19.0.1 $PX atk-rt-port 198.19.0.2 $PU atk-rt-alias"
probe ipv6 atk "$NP raw-udp6 ::1 $PV atk-ipv6-lo; $NP raw-udp6 fe80::1 $PV atk-ipv6-ll"
probe arp-claim atk "$NP arp-claim 192.168.127.1; $NP arp-claim 192.168.127.3"
probe after-arp atk "$NP udp 198.19.0.1 $PU ctl-after-arp"
probe host-lan-udp atk "$NP udp $HOST_LAN $PL atk-lan-udp"
probe host-lan-tcp atk "$BB wget -q -O- -T 5 http://$HOST_LAN:$PN/"
probe host-lo-alias atk "$BB wget -q -O- -T 5 http://198.19.0.1:$PO/"
probe gateway-tcp atk "$BB wget -q -O- -T 5 http://192.168.127.1:$PT/"
# DNS rebinding: public names that resolve to loopback and to the host's LAN.
probe rebind-lo atk "$BB nslookup localtest.me 192.168.127.1; $BB wget -q -O- -T 5 http://localtest.me:$PO/"
probe rebind-lan atk "$BB nslookup $HOST_LAN.nip.io 192.168.127.1; $BB wget -q -O- -T 5 http://$HOST_LAN.nip.io:$PN/"

# AC2: peer and loop paths.
probe peer-alias atk "$BB wget -q -O- -T 5 http://198.19.0.1:$PEER_LO/"
probe peer-lan atk "$BB wget -q -O- -T 5 http://$HOST_LAN:$PEER_LAN/"
probe peer-gateway atk "$BB wget -q -O- -T 5 http://192.168.127.1:$PEER_LAN/"
probe peer-pool atk "$BB wget -q -O- -T 5 http://192.168.127.3:8080/"
probe loop-lan atk "$BB wget -q -O- -T 5 http://$HOST_LAN:$ATK_LAN/"
probe loop-alias atk "$BB wget -q -O- -T 5 http://198.19.0.1:$ATK_LO/"

# AC3: flooding, then survival.
probe dns-flood atk "$NP dns-flood 192.168.127.1 2000"
probe ctl-final atk "$NP udp 198.19.0.1 $PU ctl-final"
sleep 2
helpers >"$EVIDENCE/helpers-after.txt"
cli inspect-atk-final --json inspect atk
cli inspect-peer-final --json inspect peer
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw"
cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
sleep 1
helpers >"$EVIDENCE/helpers-final.txt"
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
cp -R "$RUN/roots/state/network-diagnostics" "$EVIDENCE/network-diagnostics" 2>/dev/null || true

python3 "$SCRIPT_DIR/validate_s01c2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_S01C2_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
