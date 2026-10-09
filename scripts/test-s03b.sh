#!/bin/bash
# S03B: the secret-free agent journey on the launchd production manager. A lean
# `agent` VM with secrets: [], no shares and internet off reaches only its own
# S03A broker endpoint through one host-service grant; a host client submits
# tasks only through the agent's loopback publication. A second lean VM has its
# own count-only endpoint. Hostile guest requests, cross-endpoint and
# reachability probes, revocation, broker loss/restart, a manager restart and
# quota exhaustion follow. The agent's NIC is captured from inside the guest
# (host BPF needs root), and every host/guest artifact is scanned for the
# credential canary, which lives only in a temporary file keychain.
#
#   test-s03b.sh          KOALA_S03B_FAST=1 skips the trailing full `swift test`
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s03b/evidence/$STAMP"
BUILD="${KOALA_S03B_BUILD:-$ROOT/.artifacts/w02c/build}"
BROKER_BUILD="${KOALA_S03A_BUILD:-$ROOT/.artifacts/s03a/build}"
RUN="/tmp/koala-s03b-${TOKEN:0:8}"
PRIV="$(mktemp -d /tmp/koala-s03b-priv.XXXXXX)"   # canary + keychain, never scanned as evidence
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN"
chmod 700 "$EVIDENCE" "$RUN" "$PRIV"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s03b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s03b/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "evidence: $EVIDENCE"
INSTALLED=""; REGISTRY_PID=""; UPSTREAM_PID=""; BROKER_PID=""; DECOY_PID=""; CAPTURE_PID=""
KEYCHAIN="$PRIV/s03b.keychain-db"
cleanup() {
  [[ -n "$CAPTURE_PID" ]] && kill "$CAPTURE_PID" >/dev/null 2>&1 || true
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  for pid in "$BROKER_PID" "$UPSTREAM_PID" "$REGISTRY_PID" "$DECOY_PID"; do
    [[ -n "$pid" ]] && kill "$pid" >/dev/null 2>&1 || true
  done
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/broker.json" >/dev/null 2>&1 || true
  if [[ -e "$KEYCHAIN" ]]; then
    "$BBIN/koala-broker-fixture" keychain-delete "$KEYCHAIN" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  { [[ -e "$KEYCHAIN" ]] && echo "keychain present" || echo "keychain absent"; security list-keychains; } \
    >"$EVIDENCE/keychain-after.txt" 2>&1 || true
  rm -rf "$RUN" "$PRIV"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

# --- Build: production binaries (as W09B4), the broker (as S03A), guest tools.
for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tail -1 >>"$EVIDENCE/release-build.txt"
done
for product in koala-broker-example koala-broker-fixture; do
  swift build --package-path "$ROOT" --scratch-path "$BROKER_BUILD" -c release --product "$product" 2>&1 \
    | tail -1 >>"$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"; BBIN="$BROKER_BUILD/release"
shasum -a 256 "$BBIN/koala-broker-example" >"$EVIDENCE/broker/binary.sha256"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"
cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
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
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-s03b-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s03b-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-s03b-${TOKEN:0:8}" koala-s03b-guest-builder >/dev/null
docker cp "koala-s03b-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-s03b-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-s03b-${TOKEN:0:8}" >/dev/null
docker run --rm --platform linux/arm64 -v "$SCRIPT_DIR/fixtures:/src:ro" -v "$RUN:/out" koala-s03b-guest-builder \
  cc -static -O2 -Wall -Wextra -Werror -o /out/koala-s03b-probe /src/koala-s03b-probe.c >"$EVIDENCE/probe-build.txt" 2>&1
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

# Local registry for tools/busybox (no login is used; the fixture needs a password file).
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("s03b-unused-" + secrets.token_hex(8))' "$RUN/registry-password"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$RUN/registry-audit.jsonl" \
  --password-file "$RUN/registry-password" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
config = json.load(open(sys.argv[1])); config["registryLeafSHA256"] = sys.argv[2]; config["networkHelper"] = sys.argv[3]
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

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
gx() {  # NAME VM SCRIPT: a guest command, output into guest/
  # A transient 409 means the previous execution is still finishing; retry.
  for _ in $(seq 20); do
    set +e; K exec "$2" -- /bin/sh -c "$3" </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
    echo $? >"$EVIDENCE/guest/$1.exit"; set -e
    grep -q "409 CONFLICT" "$EVIDENCE/guest/$1.err" || break
    echo "retry" >>"$EVIDENCE/guest/$1.retries"; sleep 0.5
  done
}

# --- The broker side: canary keychain, hostile upstream, broker, decoy service.
security list-keychains >"$EVIDENCE/keychain-before.txt" 2>&1
"$BBIN/koala-broker-fixture" keychain-create "$KEYCHAIN" dev.koala.s03b.example "$TOKEN" "$PRIV/canary" \
  "$BBIN/koala-broker-example" >"$EVIDENCE/broker/keychain-create.txt" 2>&1
"$BBIN/koala-broker-fixture" upstream "$RUN/up.sock" "$EVIDENCE/broker/upstream-capture.jsonl" \
  >"$EVIDENCE/broker/upstream.log" 2>&1 &
UPSTREAM_PID=$!
read -r PA PB PD < <(python3 -c '
import socket
socks = [socket.socket() for _ in range(3)]
for s in socks: s.bind(("127.0.0.1", 0))
print(*[s.getsockname()[1] for s in socks])
for s in socks: s.close()')
write_config() {  # WITH_AGENT(1|0)
  python3 - "$1" "$RUN/broker.json" <<EOF
import json, os, sys
endpoints = [
  {"name": "vm-agent", "vm": "agent", "run": "agent-run", "port": $PA, "operations": ["complete", "count"], "ratePerMinute": 600, "tokenBudget": 20000},
  {"name": "vm-other", "vm": "other", "run": "other-run", "port": $PB, "operations": ["count"], "ratePerMinute": 3, "tokenBudget": 1000}]
if sys.argv[1] == "0": endpoints = endpoints[1:]
cfg = {"version": 1, "upstreamSocket": "$RUN/up.sock",
       "credential": {"service": "dev.koala.s03b.example", "account": "$TOKEN", "keychain": "$KEYCHAIN"},
       "auditLog": "$EVIDENCE/broker/audit.jsonl", "endpoints": endpoints}
tmp = sys.argv[2] + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(cfg, indent=1).encode()); os.close(fd); os.replace(tmp, sys.argv[2])
EOF
}
start_broker() {
  env -i HOME="$HOME" PATH=/usr/bin:/bin "$BBIN/koala-broker-example" "$RUN/broker.json" 2>>"$EVIDENCE/broker/broker.stderr" &
  BROKER_PID=$!
  for _ in $(seq 50); do [[ "$(grep -c ready "$EVIDENCE/broker/broker.stderr" 2>/dev/null)" -ge "$1" ]] && break; sleep 0.1; done
}
write_config 1; cp "$RUN/broker.json" "$EVIDENCE/broker/config.json"
for _ in $(seq 50); do [[ -S "$RUN/up.sock" ]] && break; sleep 0.1; done
start_broker 1
ps -E -ww -o pid=,command= -p "$BROKER_PID" >"$EVIDENCE/broker/ps-env.txt"
# An ungranted decoy host service on loopback (must stay unreachable from guests).
python3 -c '
import socket, sys
s = socket.socket(); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(8)
while True:
    c, _ = s.accept(); open(sys.argv[2], "a").write("decoy-connection\n"); c.close()' "$PD" "$EVIDENCE/decoy.log" &
DECOY_PID=$!
echo "PA=$PA PB=$PB PD=$PD" >"$EVIDENCE/ports.txt"

# --- The VMs.
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
python3 - "$RUN" "$REGISTRY/tools/busybox:v1" "$PA" "$PB" <<'PY'
import json, sys
run, image, pa, pb = sys.argv[1:5]
def doc(name, mode, port, publish, process=None):
    spec = {"name": name, "mode": mode, "profile": "lean",
            "image": {"kind": "oci", "reference": image, "platform": "linux/arm64"},
            "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
            "network": {"internet": False,
                        "allow": [{"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [int(port)]}],
                        "publish": publish},
            "shares": [], "volumes": [], "secrets": []}
    if process: spec["process"] = {"arguments": process}
    return {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": spec}
json.dump(doc("agent", "service", pa, [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}],
              ["/bin/sh", "-c", "mkdir -p /srv/agent/cgi-bin && exec /bin/busybox httpd -f -p 8080 -h /srv/agent"]), open(f"{run}/agent.json", "w"), indent=2)
json.dump(doc("other", "environment", pb, []), open(f"{run}/other.json", "w"), indent=2)
PY
cp "$RUN/agent.json" "$RUN/other.json" "$EVIDENCE/cases/"
kcase create-agent -- create -f "$RUN/agent.json" --wait --timeout 120
kcase start-agent -- start agent --wait --timeout 300
kcase create-other -- create -f "$RUN/other.json" --wait --timeout 120
kcase start-other -- start other --wait --timeout 300
published_port() {  # INSPECT_NAME: wait for Running with a publication, print its host port
  for _ in $(seq 60); do
    kcase "$1" -- inspect --json agent
    python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
assert d["observedState"] == "Running" and d["network"]["published"]
print(d["network"]["published"][0]["hostPort"])' "$EVIDENCE/cases/$1.out" 2>/dev/null && return 0
    sleep 1
  done
  echo "agent not running with a publication" >&2; return 1
}
HP="$(published_port inspect-agent)"
kcase inspect-other -- inspect --json other
echo "HP=$HP" >>"$EVIDENCE/ports.txt"

# Guest tools (no secret: the probe, the CGI and the broker's address/port).
setup_guest() {  # VM PORT
  gx "mkdir-$1" "$1" 'mkdir -p /opt/s03b /srv/agent/cgi-bin && echo ok'
  kcase "cp-probe-$1" -- cp "$RUN/koala-s03b-probe" "$1:/opt/s03b/probe"
  gx "resolve-$1" "$1" "chmod 755 /opt/s03b/probe; nslookup host-1.koala.internal 2>&1; \
    ip=\$(nslookup host-1.koala.internal 2>/dev/null | sed -n 's/^Address[^:]*: *\\([0-9.]*\\)\$/\\1/p' | tail -1); \
    printf 'BROKER=%s\\nPORT=%s\\n' \"\$ip\" $2 >/opt/s03b/env; cat /opt/s03b/env"
}
setup_guest agent "$PA"
setup_guest other "$PB"
cat >"$RUN/task.cgi" <<'CGI'
#!/bin/sh
# S03B agent task endpoint: ?op=complete|count&text=[A-Za-z0-9:_.+-]
. /opt/s03b/env
op=$(echo "$QUERY_STRING" | sed -n 's/.*op=\([a-z]*\).*/\1/p')
text=$(echo "$QUERY_STRING" | sed -n 's/.*text=\([A-Za-z0-9:_.+-]*\).*/\1/p' | tr '+' ' ')
key=prompt; [ "$op" = count ] && key=text
body="{\"version\":1,\"operation\":\"$op\",\"input\":{\"$key\":\"$text\"}}"
req=/tmp/s03b-req.$$
printf 'POST /v1/invoke HTTP/1.1\r\nHost: broker\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s' \
  "${#body}" "$body" >"$req"
printf 'Content-Type: text/plain\r\n\r\n'
/opt/s03b/probe send "$BROKER" "$PORT" "$req"
rm -f "$req"
CGI
kcase cp-cgi -- cp "$RUN/task.cgi" "agent:/srv/agent/cgi-bin/task"
gx cgi-mode agent 'chmod 755 /srv/agent/cgi-bin/task && ls -l /srv/agent/cgi-bin'
# A second agent listener that is never published (must stay unreachable).
gx unpublished agent 'busybox httpd -p 9090 -h /srv/agent && echo started'
gx agent-ip agent "ip -4 addr show eth0 | sed -n 's/.*inet \\([0-9.]*\\).*/\\1/p'"
AGENT_IP="$(head -1 "$EVIDENCE/guest/agent-ip.out")"

# --- Phase 1, under packet capture of the agent's NIC.
K exec agent -- /opt/s03b/probe capture eth0 /opt/s03b/capture.pcap /opt/s03b/stop \
  >"$EVIDENCE/guest/capture.out" 2>"$EVIDENCE/guest/capture.err" </dev/null &
CAPTURE_PID=$!
sleep 2

host_task() {  # NAME QUERY
  python3 "$SCRIPT_DIR/s03b_host.py" "$HP" "$2" >"$EVIDENCE/cases/host-$1.json" 2>&1 || true
}
# 1. Host -> guest -> broker.
host_task complete 'op=complete&text=summarize+s03b'
host_task count 'op=count&text=one+two+three'
host_task reflect 'op=complete&text=fixture:reflect'

# 2. Guest-direct requests (raw bytes written in the guest, sent by the probe).
greq() {  # NAME VM BODY [PATH]: one raw request from VM to its own endpoint
  local path="${4:-/v1/invoke}"
  gx "$1" "$2" ". /opt/s03b/env; body='$3'; \
    printf 'POST $path HTTP/1.1\\r\\nHost: broker\\r\\nContent-Type: application/json\\r\\nContent-Length: %d\\r\\nConnection: close\\r\\n\\r\\n%s' \
    \${#body} \"\$body\" >/tmp/r; /opt/s03b/probe send \$BROKER \$PORT /tmp/r"
}
greq direct-complete agent '{"version":1,"operation":"complete","input":{"prompt":"direct from agent"}}'
greq forged-vmid agent '{"version":1,"operation":"complete","input":{"prompt":"x"},"vmId":"other"}'
greq forged-runid agent '{"version":1,"operation":"complete","input":{"prompt":"x"},"runId":"other-run"}'
greq forged-endpoint agent '{"version":1,"operation":"count","input":{"text":"x"},"endpoint":"vm-other"}'
greq arbitrary-url agent '{"version":1,"operation":"complete","input":{"prompt":"x","url":"http://198.51.100.7/"}}'
greq admin-path agent '{"version":1,"operation":"count","input":{"text":"x"}}' /v1/admin
for f in redirect reflect reflect-b64 reflect-header oversize malformed delay; do
  greq "fixture-$f" agent "{\"version\":1,\"operation\":\"complete\",\"input\":{\"prompt\":\"fixture:$f\"}}"
done
greq other-complete other '{"version":1,"operation":"complete","input":{"prompt":"other wants complete"}}'
for i in 1 2 3 4; do greq "other-rate-$i" other "{\"version\":1,\"operation\":\"count\",\"input\":{\"text\":\"r $i\"}}"; done

# 3. Cross-endpoint and reachability.
dial() {  # NAME VM IP PORT
  gx "$1" "$2" "printf 'GET / HTTP/1.1\\r\\nHost: x\\r\\nConnection: close\\r\\n\\r\\n' >/tmp/d; \
    . /opt/s03b/env; ip=$3; [ \"\$ip\" = BROKER ] && ip=\$BROKER; /opt/s03b/probe send \$ip $4 /tmp/d"
}
dial agent-to-other-endpoint agent BROKER "$PB"
dial other-to-agent-endpoint other BROKER "$PA"
dial agent-to-decoy agent BROKER "$PD"
dial agent-to-gateway agent 192.168.127.1 "$PA"
dial agent-to-internet agent 1.0.0.1 80
dial other-to-agent-8080 other "$AGENT_IP" 8080
dial other-to-agent-9090 other "$AGENT_IP" 9090
gx agent-wget-internet agent 'wget -q -T 4 -O /dev/null http://1.0.0.1/ && echo reached || echo denied'
lsof -nP -a -p "$(pgrep -f -- "$MANAGER --config" | head -1)" -iTCP >"$EVIDENCE/manager-tcp.txt" 2>&1 || true
lsof -nP -iTCP -sTCP:LISTEN >"$EVIDENCE/host-tcp-listen.txt" 2>&1 || true

# 4a. Revocation during an in-flight guest call, then restore.
greq_bg() { K exec agent -- /bin/sh -c ". /opt/s03b/env; body='{\"version\":1,\"operation\":\"complete\",\"input\":{\"prompt\":\"fixture:delay revoke\"}}'; \
  printf 'POST /v1/invoke HTTP/1.1\\r\\nHost: b\\r\\nContent-Type: application/json\\r\\nContent-Length: %d\\r\\n\\r\\n%s' \${#body} \"\$body\" >/tmp/rv; \
  /opt/s03b/probe send \$BROKER \$PORT /tmp/rv" </dev/null >"$EVIDENCE/guest/revoke-inflight.out" 2>&1; }
greq_bg & INFLIGHT=$!
sleep 3
write_config 0; date +%s.%N >"$EVIDENCE/revoke-at.txt"; kill -HUP "$BROKER_PID"
wait "$INFLIGHT" || true
sleep 1
greq after-revoke agent '{"version":1,"operation":"count","input":{"text":"after revoke"}}'
host_task after-revoke 'op=count&text=after+revoke'
write_config 1; kill -HUP "$BROKER_PID"; sleep 1
host_task after-restore 'op=count&text=restored'

# 4b. Broker absent, then restarted.
kill -TERM "$BROKER_PID"; wait "$BROKER_PID" 2>/dev/null || true; BROKER_PID=""
greq broker-absent agent '{"version":1,"operation":"count","input":{"text":"no broker"}}'
host_task broker-absent 'op=count&text=no+broker'
start_broker 2
host_task broker-restarted 'op=complete&text=after+broker+restart'

# End of the capture; retrieve it.
gx capture-stop agent 'touch /opt/s03b/stop && sleep 1 && ls -l /opt/s03b/capture.pcap'
wait "$CAPTURE_PID" || true; CAPTURE_PID=""
kcase cp-capture -- cp agent:/opt/s03b/capture.pcap "$EVIDENCE/guest/agent-eth0.pcap"

# Guest-visible state (all of it is scanned).
for vm in agent other; do
  gx "env-$vm" "$vm" 'env; echo ---; tr "\0" "\n" </proc/1/environ'
  gx "run-$vm" "$vm" 'ls -laR /run 2>&1; for f in $(find /run -type f -size -64k 2>/dev/null); do echo "== $f"; cat "$f" 2>/dev/null; done'
  gx "mounts-$vm" "$vm" 'cat /proc/mounts'
  gx "secrets-$vm" "$vm" '[ -e /run/secrets ] && ls -la /run/secrets || echo no-run-secrets'
done
kcase logs-agent -- logs agent
kcase console-agent -- console agent

# 5. Manager restart: graceful stop with VMs, start, VMs back; same grants.
kcase manager-stop -- system stop --stop-vms --timeout 300
kcase manager-start -- system start --timeout 120
kcase restart-agent -- start agent --wait --timeout 300
kcase restart-other -- start other --wait --timeout 300
HP="$(published_port inspect-agent-2)"
echo "HP2=$HP" >>"$EVIDENCE/ports.txt"
host_task after-manager-restart 'op=complete&text=after+manager+restart'
gx env-agent-2 agent 'env; [ -e /run/secrets ] && ls -la /run/secrets || echo no-run-secrets'
greq other-after-restart other '{"version":1,"operation":"count","input":{"text":"other again"}}'

# 6. Quota: exhaust the agent's budget last.
host_task spend 'op=complete&text=fixture:tokens+30000'
host_task budget-exhausted 'op=complete&text=over+budget'

# --- Teardown and scans.
kcase stop-agent -- stop agent --wait --timeout 300
kcase stop-other -- stop other --wait --timeout 300
ps -axww -o args >"$RUN/ps.txt"
kill -TERM "$BROKER_PID"; wait "$BROKER_PID" 2>/dev/null || true; BROKER_PID=""
kill "$UPSTREAM_PID" >/dev/null 2>&1 || true; UPSTREAM_PID=""
cp "$EVIDENCE/broker/upstream-capture.jsonl.peak" "$EVIDENCE/broker/upstream-peak.json" 2>/dev/null || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" \( -name 'koala*' -o -name '*broker*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
CANARY_FILE="$PRIV/canary" python3 "$SCRIPT_DIR/validate_s03b.py" scan "$EVIDENCE" "$RUN/roots" "$RUN/rt" "$RUN/ps.txt" \
  "$EVIDENCE/crash-reports.txt" >"$EVIDENCE/canary-scan.json"
kcase rm-agent -- rm agent --wait --timeout 120
kcase rm-other -- rm other --wait --timeout 120
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_s03b.py" check "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
if [[ -z "${KOALA_S03B_FAST:-}" ]]; then
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 \
    | tee "$EVIDENCE/full-swift-test.txt" | tail -3
fi
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
