#!/bin/bash
# S01B2A: production network sessions on real lean guests under the
# launchd-installed manager: guest configuration, egress per spec, helper /
# worker / manager loss, compile refusal and the no-helper refusal.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s01b2a/evidence/$STAMP"
BUILD="${KOALA_S01B2A_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s01b2a-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s01b2a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s01b2a/swiftpm-module-cache"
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
  --tag koala-s01b2a-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s01b2a-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-s01b2a-${TOKEN:0:8}" koala-s01b2a-guest-builder >/dev/null
docker cp "koala-s01b2a-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-s01b2a-${TOKEN:0:8}" >/dev/null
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

cli start system start --timeout 120

# Host services: one granted, one not, one on the host's own LAN address.
HOST_LAN="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
echo "${HOST_LAN:-none}" >"$EVIDENCE/host-lan.txt"
python3 - "$RUN/services.json" <<'PY' &
import http.server, json, socket, sys, threading
def serve(host, body):
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200); self.end_headers(); self.wfile.write(body)
        def log_message(self, *a): pass
    server = http.server.ThreadingHTTPServer((host, 0), H)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]
ports = {"granted": serve("127.0.0.1", b"granted-ok"), "other": serve("127.0.0.1", b"other-port"),
         "lan": serve("0.0.0.0", b"host-lan")}
json.dump(ports, open(sys.argv[1], "w"))
threading.Event().wait()
PY
SERVICES=$!
trap 'kill $SERVICES 2>/dev/null; cleanup' EXIT INT TERM
for _ in $(seq 50); do [[ -s "$RUN/services.json" ]] && break; sleep 0.1; done
cp "$RUN/services.json" "$EVIDENCE/services.json"
P1="$(jf "$RUN/services.json" '["granted"]')"; P2="$(jf "$RUN/services.json" '["other"]')"; P3="$(jf "$RUN/services.json" '["lan"]')"
dscacheutil -q host -a name example.com >"$EVIDENCE/host-dns.txt" 2>&1 || true

# 1. A granted-only VM and an internet VM, each with its own helper session.
vm_doc net-grant "{\"internet\":false,\"allow\":[{\"kind\":\"host-service\",\"address\":\"127.0.0.1\",\"protocol\":\"tcp\",\"ports\":[$P1]}]}"
vm_doc net-internet '{"internet":true}'
cli create-grant create -f "$RUN/net-grant.json" --wait
cli create-internet create -f "$RUN/net-internet.json" --wait
for vm in net-grant net-internet; do
  "$KOALA" --socket "$SOCK" inspect --json "$vm" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])' >"$RUN/id-$vm"
done
helpers >"$EVIDENCE/helpers-before.txt"
cli start-grant start net-grant --wait --timeout 300
helpers >"$EVIDENCE/helpers-grant.txt"
cli start-internet start net-internet --wait --timeout 300
helpers >"$EVIDENCE/helpers-both.txt"
GRANT_HELPER="$(cat "$EVIDENCE/helpers-grant.txt" | tr -d ' ')"
INTERNET_HELPER="$(comm -13 <(tr ' ' '\n' <"$EVIDENCE/helpers-grant.txt" | sed '/^$/d' | sort) <(tr ' ' '\n' <"$EVIDENCE/helpers-both.txt" | sed '/^$/d' | sort) | head -1)"
echo "$GRANT_HELPER $INTERNET_HELPER" >"$EVIDENCE/helper-pids.txt"
cli inspect-grant --json inspect net-grant
cli inspect-internet --json inspect net-internet
ps -o pid,ppid,command -p "$GRANT_HELPER" -p "$INTERNET_HELPER" >"$EVIDENCE/helper-ps.txt" 2>&1 || true
pgrep -f -- "$MANAGER --config" >"$EVIDENCE/manager-pid.txt" || true

# AC1: guest network configuration.
BB=/bin/busybox
probe grant-config net-grant "$BB ifconfig eth0 && cat /etc/resolv.conf && cat /proc/net/route && $BB ifconfig eth0 | $BB grep -q 'inet addr:192.168.127.2' && $BB ifconfig eth0 | $BB grep -q 'Mask:255.255.255.0' && $BB grep -q '^nameserver 192.168.127.1' /etc/resolv.conf && $BB awk '\$2==\"00000000\"{print \$3}' /proc/net/route | $BB grep -qx 017FA8C0"
# AC2: egress per spec (internet off, one host-service grant).
probe grant-alias-dns net-grant "$BB nslookup host-1.koala.internal 192.168.127.1 | $BB grep -q 198.19.0.1"
probe grant-granted net-grant "$BB wget -q -O- -T 5 http://198.19.0.1:$P1/ | $BB grep -qx granted-ok"
probe grant-other-port net-grant "$BB wget -q -O- -T 5 http://198.19.0.1:$P2/"
probe grant-gateway net-grant "$BB wget -q -O- -T 5 http://192.168.127.1:$P1/"
probe grant-public-dns net-grant "$BB nslookup example.com 192.168.127.1"
[[ -n "$HOST_LAN" ]] && probe grant-host-lan net-grant "$BB wget -q -O- -T 5 http://$HOST_LAN:$P3/"
# AC2: internet on, no grants.
probe internet-config net-internet "$BB ifconfig eth0 | $BB grep -q 'inet addr:192.168.127.2'"
probe internet-dns net-internet "$BB nslookup example.com 192.168.127.1"
probe internet-http net-internet "$BB wget -q -O- -T 10 http://example.com/ | $BB grep -qi 'example domain'"
probe internet-alias net-internet "$BB wget -q -O- -T 5 http://198.19.0.1:$P1/"
[[ -n "$HOST_LAN" ]] && probe internet-host-lan net-internet "$BB wget -q -O- -T 5 http://$HOST_LAN:$P3/"

# AC4: the worker sandbox gains no network allowance.
for vm in net-grant net-internet; do
  run="$("$KOALA" --socket "$SOCK" inspect --json "$vm" | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"])')"
  find "$RUN/rt/$run" -maxdepth 1 -name '*.sb' -exec cp {} "$EVIDENCE/sandbox-$vm.sb" \;
  cp "$RUN/rt/$run/bootstrap.json" "$EVIDENCE/bootstrap-$vm.json" 2>/dev/null || true
done

# AC3: helper SIGKILL degrades its VM and releases its session.
kill -9 "$GRANT_HELPER"
wait_state net-grant Degraded 30 || true
cli inspect-grant-after-helper --json inspect net-grant
probe grant-after-helper net-grant "$BB wget -q -O- -T 5 http://198.19.0.1:$P1/"
helpers >"$EVIDENCE/helpers-after-helper-kill.txt"
cli stop-grant stop net-grant --wait --timeout 300

# AC3: worker SIGKILL closes the internet VM's session.
INTERNET_RUN="$(jf "$EVIDENCE/cli/inspect-internet.out" '["currentRunId"]')"
pkill -9 -f -- "--run-dir $RUN/rt/$INTERNET_RUN" || true
wait_state net-internet Failed 30 || true
sleep 3
cli inspect-internet-after-worker --json inspect net-internet
helpers >"$EVIDENCE/helpers-after-worker-kill.txt"

# AC3: manager SIGKILL ends the helper; recovery marks the VM Degraded.
cli start-grant-2 start net-grant --wait --timeout 300
helpers >"$EVIDENCE/helpers-before-manager-kill.txt"
launchctl kill SIGKILL "$JOB"
sleep 3
helpers >"$EVIDENCE/helpers-after-manager-kill.txt"
cli restart system start --timeout 120
wait_state net-grant Degraded 30 || true
cli inspect-grant-after-manager --json inspect net-grant
cli stop-grant-2 stop net-grant --wait --timeout 300

# AC4: a spec that does not compile against the host fails before any worker.
vm_doc net-bad-lan '{"internet":false,"allow":[{"kind":"lan","cidr":"192.168.0.0/16","protocol":"tcp","ports":[22]}]}'
cli create-bad create -f "$RUN/net-bad-lan.json" --wait
cli start-bad start net-bad-lan --wait --timeout 300
cli inspect-bad --json inspect net-bad-lan
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-after-bad.txt" || true

# AC4: without a configured helper, requested authority is refused.
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw"
cli stop-all system stop --stop-vms --timeout 300
python3 - "$RUN/manager.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1])); config.pop("networkHelper", None)
json.dump(config, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cli start-nohelper system start --timeout 120
cli start-grant-nohelper start net-grant --wait --timeout 300
cli inspect-grant-nohelper --json inspect net-grant
vm_doc net-plain '{"internet":true}'
cli create-plain create -f "$RUN/net-plain.json" --wait
"$KOALA" --socket "$SOCK" inspect --json net-plain | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])' >"$RUN/id-net-plain"
cli start-plain start net-plain --wait --timeout 300
probe plain-no-nic net-plain "$BB ifconfig eth0"
helpers >"$EVIDENCE/helpers-nohelper.txt"
cp "$EVIDENCE/events.raw" "$EVIDENCE/events-with-helper.raw"
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw"

cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
sleep 1
helpers >"$EVIDENCE/helpers-final.txt"
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/state-final.sqlite3'"
sqlite3 "$EVIDENCE/state-final.sqlite3" "PRAGMA journal_mode=DELETE" >/dev/null
cp -R "$RUN/roots/state/network-diagnostics" "$EVIDENCE/network-diagnostics" 2>/dev/null || true

python3 "$SCRIPT_DIR/validate_s01b2a.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_S01B2A_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
