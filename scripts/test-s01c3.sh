#!/bin/bash
# S01C3 + W09B5: the developer-attended host route, VPN, interface and
# sleep/wake session. A lean service VM keeps guest UDP and TCP flows to a
# public address, an attached exec and a published port running while the
# developer runs scripts/s01c3-session.sh with sudo; everything is timestamped.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s01c3/evidence/$STAMP"
BUILD="${KOALA_S01C3_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s01c3-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s01c3/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s01c3/swiftpm-module-cache"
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
  pkill -f -- "-F $EVIDENCE/launchd-manager.log" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor koala-network-fixture; do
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
  --tag koala-s01c3-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s01c3-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-s01c3-${TOKEN:0:8}" koala-s01c3-guest-builder >/dev/null
docker cp "koala-s01c3-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-s01c3-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-s01c3-${TOKEN:0:8}" >/dev/null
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

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
# Prefixes every line with the host's time.
stamp() { perl -MTime::HiRes=time -ne 'BEGIN { $| = 1 } printf "%.3f %s", time, $_'; }
ROUTES_FIXTURE="$REL/koala-network-fixture"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/probes" "$RUN/site"
SITE="$(cd "$RUN/site" && pwd -P)"; echo "s01c3-ok" >"$SITE/index.html"
netstat -rn -f inet >"$EVIDENCE/netstat-before.txt"
"$ROUTES_FIXTURE" routes-snapshot >"$EVIDENCE/routes-before.json" 2>&1 || true

# The manager log, timestamped as it is written.
touch "$EVIDENCE/launchd-manager.log"
tail -n +1 -F "$EVIDENCE/launchd-manager.log" 2>/dev/null | stamp >"$EVIDENCE/manager-ts.log" &
cli start system start --timeout 120

python3 - "$RUN/svc.json" "$REGISTRY/tools/busybox:v1" "$SITE" <<'PY'
import json, sys
path, image, site = sys.argv[1:4]
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": "svc", "mode": "service", "profile": "lean",
    "image": {"kind": "oci", "reference": image, "platform": "linux/arm64"},
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/busybox", "httpd", "-f", "-p", "8080", "-h", "/srv"]},
    "network": {"internet": True, "allow": [],
                "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}]},
    "shares": [{"source": site, "destination": "/srv", "readOnly": True}],
    "volumes": [], "secrets": []}}, open(path, "w"), indent=2)
PY
# Admission refuses new VMs under memory pressure: wait for level 1.
for _ in $(seq 300); do [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 1 ]] && break; sleep 1; done
sysctl -n kern.memorystatus_vm_pressure_level >"$EVIDENCE/pressure-at-create.txt"
kcase create -- create -f "$RUN/svc.json" --wait --timeout 120
kcase start -- start svc --wait --timeout 300
kcase inspect-before -- inspect --json svc
PORT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["network"]["published"][0]["hostPort"])' "$EVIDENCE/cases/inspect-before.out")"

# Guest probes: DNS for example.com at 1.0.0.1 over UDP (busybox nslookup, a
# new flow each time; busybox nc has no UDP) and over one long-lived TCP
# connection (a 29-byte query with its 2-byte length prefix, every second).
Q='\022\064\001\000\000\001\000\000\000\000\000\000\007example\003com\000\000\001\000\001'
UDP_PROBE="while [ ! -e /s01c3-stop ]; do if nslookup -timeout=1 -retry=1 example.com 1.0.0.1 >/dev/null 2>&1; then echo udp-ok; else echo udp-fail; fi; sleep 0.5; done; echo udp-done"
TCP_PROBE="while [ ! -e /s01c3-stop ]; do echo tcp-open; (while [ ! -e /s01c3-stop ]; do printf '\000\035$Q'; sleep 1; done) | nc -w 3 1.0.0.1 53 | while n=\$(dd bs=64 count=1 2>/dev/null | wc -c) && [ \"\$n\" -gt 0 ]; do echo tcp-rx; done; echo tcp-closed; sleep 1; done; echo tcp-done"
TICKS='i=0; while [ ! -e /s01c3-stop ]; do i=$((i+1)); echo tick-$i; sleep 1; done; echo ticks-done; exit 0'
# The guest's egress to the target, recorded before the probes start.
kcase net-check -- exec svc -- /bin/sh -c "nslookup -timeout=1 -retry=1 example.com 1.0.0.1; echo udp=\$?; nc -w 3 1.0.0.1 53 </dev/null; echo tcp=\$?"
PROBE_PIDS=()
probe() {  # NAME SCRIPT: an attached exec, stdout timestamped, its exit code kept
  ( set +e; "$KOALA" --socket "$SOCK" exec svc -- /bin/sh -c "$2" </dev/null 2>"$EVIDENCE/probes/$1.err"
    echo $? >"$EVIDENCE/probes/$1.exit" ) | stamp >"$EVIDENCE/probes/$1.log" &
  PROBE_PIDS+=($!)
}
probe udp "$UDP_PROBE"; probe tcp "$TCP_PROBE"; probe ticks "$TICKS"
( while [ ! -e "$RUN/stop-host" ]; do
    code="$(curl -s -m 1 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/index.html" || true)"
    echo "http-$code"; sleep 0.5
  done ) | stamp >"$EVIDENCE/probes/http.log" &
PROBE_PIDS+=($!)
sleep "${KOALA_S01C3_SETTLE:-8}"

# The developer's privileged session (scripts/s01c3-session.sh). A dry run
# (KOALA_S01C3_DRY) skips it, to check the harness itself.
STEPLOG="$EVIDENCE/steps.log"; : >"$STEPLOG"; chmod 600 "$STEPLOG"
STEPLOG_START="$(date +%s)"
printf 'sudo bash %s %s\n' "$SCRIPT_DIR/s01c3-session.sh" "$STEPLOG" >"$EVIDENCE/session-command.txt"
printf 'READY %s' "$(cat "$EVIDENCE/session-command.txt")" >"$EVIDENCE/ready.txt"
if [[ -n "${KOALA_S01C3_DRY:-}" ]]; then
  printf '%s dry-run cleanup\n' "$(now)" >>"$STEPLOG"
fi
# While the utun is up, an independent classification of the host routes.
for _ in $(seq 5400); do
  if grep -q " utun-up" "$STEPLOG" && [[ ! -e "$EVIDENCE/routes-utun.json" ]]; then
    "$ROUTES_FIXTURE" routes-snapshot >"$EVIDENCE/routes-utun.json" 2>&1 || true
    netstat -rn -f inet >"$EVIDENCE/netstat-utun.txt"
  fi
  grep -q " cleanup$" "$STEPLOG" && break
  sleep 0.5
done
grep -q " cleanup$" "$STEPLOG" || echo "the session did not finish" >&2
sleep 5

# After: the host is as before, the VM works, then everything is stopped.
netstat -rn -f inet >"$EVIDENCE/netstat-after.txt"
# The system's own sleep/wake record for the session.
pmset -g log | awk -v s="$(date -r "${STEPLOG_START:-0}" '+%Y-%m-%d %H:%M:%S')" \
  '($1 " " $2) >= s && (($4 == "Wake" && $5 != "Requests") || $4 == "Sleep" || $4 == "DarkWake")' >"$EVIDENCE/pmset-log.txt" 2>&1 || true
ifconfig >"$EVIDENCE/ifconfig-after.txt"
networksetup -getairportpower en0 >"$EVIDENCE/wifi-after.txt" 2>&1 || true
"$ROUTES_FIXTURE" routes-snapshot >"$EVIDENCE/routes-after.json" 2>&1 || true
kcase stop-probes -- exec svc -- /bin/sh -c 'touch /s01c3-stop'
touch "$RUN/stop-host"
for pid in "${PROBE_PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
kcase inspect-after -- inspect --json svc
kcase exec-after -- exec svc -- /bin/sh -c 'echo after-ok'
kcase logs-after -- logs svc --execution "$(sed -n 's/^execution //p' "$EVIDENCE/cases/exec-after.err" | head -1)"
kcase stats-after -- stats --json svc
kcase stop -- stop svc --wait --timeout 300
kcase rm -- rm svc --wait --timeout 120
kcase list-final -- list --json
cli stop-final system stop --stop-vms --timeout 300
cp -R "$RUN/roots/state" "$EVIDENCE/state" 2>/dev/null || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
sleep 1; pkill -f -- "-F $EVIDENCE/launchd-manager.log" 2>/dev/null || true
python3 "$SCRIPT_DIR/validate_s01c3.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
