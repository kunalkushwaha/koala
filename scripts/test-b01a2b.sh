#!/bin/bash
# B01A2b: the built-in broker end to end on the launchd production manager.
# A lean VM with secrets: [], internet off and one broker grant reaches a
# hostile TLS upstream through the App-Sandboxed koala-broker the manager
# supervises. The credential is a random canary in the user's LOGIN keychain
# (approved 2026-10-09: uniquely named, deleted in a cleanup trap and checked),
# trusted only to the test KoalaBroker.app. Then: broker SIGKILL and recovery
# without a VM restart, an attach refusal (GRANT_REQUIRED), stop/start, and a
# canary scan of evidence, VM state, process lists and crash reports.
#
#   test-b01a2b.sh          KOALA_B01A2B_FAST=1 skips the trailing swift test
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/b01a2b/evidence/$STAMP"
BUILD="${KOALA_B01A2B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-b01a2b-$TAG"
PRIV="$(mktemp -d /tmp/koala-b01a2b-priv.XXXXXX)"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN"
chmod 700 "$EVIDENCE" "$RUN" "$PRIV"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/b01a2b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/b01a2b/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
SERVICE=dev.koala.broker-credential.v1
ACCOUNT="b01a2b-$TAG"
echo "evidence: $EVIDENCE"
INSTALLED=""; REGISTRY_PID=""; UPSTREAM_PID=""; CANARY_MADE=""
cleanup() {
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    "$KOALA" --socket "$SOCK" credential rm "$ACCOUNT" >"$EVIDENCE/credential-rm.txt" 2>&1 || true
  fi
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  for pid in "$UPSTREAM_PID" "$REGISTRY_PID"; do [[ -n "$pid" ]] && kill "$pid" >/dev/null 2>&1 || true; done
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  if [[ -n "$CANARY_MADE" ]]; then
    # The item trusts only the broker, so other programs cannot delete it
    # (errSecInvalidOwnerEdit); Apple's `security` tool can.
    security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    echo "present" >"$EVIDENCE/keychain-after.txt"; echo "B01A2b: LOGIN KEYCHAIN CANARY REMAINS ($ACCOUNT)" >&2
  else
    echo "absent" >"$EVIDENCE/keychain-after.txt"
  fi
  rm -rf "$RUN" "$PRIV"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

# --- Build: production binaries, the broker bundle, guest tools (as S03B).
for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor koala-broker koala-broker-fixture; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tail -1 >>"$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
FIXTURE_BIN="$RUN/koala-broker-fixture"; cp "$REL/koala-broker-fixture" "$FIXTURE_BIN"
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
cp "$REL/koala-broker" "$RUN/koala-broker"
bash "$ROOT/scripts/koala-broker-app.sh" "$RUN/koala-broker" "$RUN/KoalaBroker.app"
BROKER_BIN="$RUN/KoalaBroker.app/Contents/MacOS/koala-broker"
codesign -d --entitlements :- "$RUN/KoalaBroker.app" >"$EVIDENCE/broker/entitlements.plist" 2>/dev/null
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
  --tag koala-b01a2b-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-b01a2b-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-b01a2b-$TAG" koala-b01a2b-guest-builder >/dev/null
docker cp "koala-b01a2b-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-b01a2b-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-b01a2b-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

# Local registry (tools/busybox), as S03B.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("b01a2b-unused-" + secrets.token_hex(8))' "$RUN/registry-password"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$RUN/registry-audit.jsonl" \
  --password-file "$RUN/registry-password" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"

# The hostile TLS upstream (B01A1's), pinned by its own self-signed leaf.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/b01a1_upstream.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" >"$EVIDENCE/broker/upstream.log" 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"

# The canary credential: random, in a private file (never argv). It is stored
# through `koala credential set`, so koala-broker writes the login-keychain
# item itself (an item another program made would need the keychain password).
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("b2" + secrets.token_hex(20))' "$PRIV/canary"
chmod 600 "$PRIV/canary"

# manager.json: registry pin, network helper and broker helper.
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$BROKER_BIN" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]
c["networkHelper"] = sys.argv[3]; c["brokerHelper"] = sys.argv[4]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
STATE_ROOT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["stateRoot"])' "$RUN/manager.json")"
# The policy, as a version-2 file added through the manager (`koala policy add`)
# once the key is stored (rc.4 security pass: policies are no longer read from
# a directory; the manager pushes its stored set to the broker).
python3 - "$RUN/b01a2b-test.json" "$ORIGIN" "$PIN" "$ACCOUNT" <<'PY'
import json, os, sys
path, origin, pin, account = sys.argv[1:5]
policy = {"version": 2, "name": "b01a2b-test", "upstream": {"origin": origin, "tlsPinSHA256": pin},
  "keys": {"api": account}, "add": [{"header": "authorization", "value": "Bearer {key:api}"}],
  "rules": [{"method": "POST", "path": "/v1/chat/completions"}, {"method": "GET", "path": "/v1/models"}],
  "requestHeaders": ["content-type", "accept"], "responseHeaders": ["content-type", "x-request-id"],
  "body": {"maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": {"model": ["model-a"]}},
  "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 4, "timeoutSeconds": 30, "idleSeconds": 10},
  "guestEnvironment": {"OPENAI_BASE_URL": "http://{grant}.broker.koala.internal/v1", "OPENAI_API_KEY": "koala-brokered"}}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(policy, indent=1).encode()); os.close(fd)
PY
cp "$RUN/b01a2b-test.json" "$EVIDENCE/broker/policy.json"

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
gx() {  # NAME VM SCRIPT (retries a transient 409)
  for _ in $(seq 20); do
    set +e; K exec "$2" -- /bin/sh -c "$3" </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
    echo $? >"$EVIDENCE/guest/$1.exit"; set -e
    grep -q "409 CONFLICT" "$EVIDENCE/guest/$1.err" || break
    sleep 0.5
  done
}
broker_pid() { pgrep -f -- "$BROKER_BIN" | head -1; }
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
CANARY_MADE=1
set +e; K credential set "$ACCOUNT" --value-stdin --json <"$PRIV/canary" >"$EVIDENCE/cases/credential-set.out" 2>"$EVIDENCE/cases/credential-set.err"
echo $? >"$EVIDENCE/cases/credential-set.exit"; set -e
kcase credential-inspect -- credential inspect "$ACCOUNT" --json
kcase policy-add -- policy add -f "$RUN/b01a2b-test.json"
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-during.txt"

python3 - "$RUN" "$REGISTRY/tools/busybox:v1" <<'PY'
import json, sys
run, image = sys.argv[1:3]
def doc(name, policy):
    return {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
        "name": name, "mode": "environment", "profile": "lean",
        "image": {"kind": "oci", "reference": image, "platform": "linux/arm64"},
        "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
        "network": {"internet": False, "allow": [{"kind": "broker", "name": "openai", "policy": policy}], "publish": []},
        "shares": [], "volumes": [], "secrets": []}}
json.dump(doc("agent", "b01a2b-test"), open(f"{run}/agent.json", "w"), indent=2)
json.dump(doc("refused", "no-such-policy"), open(f"{run}/refused.json", "w"), indent=2)
PY
cp "$RUN/agent.json" "$RUN/refused.json" "$EVIDENCE/cases/"
kcase create-agent -- create -f "$RUN/agent.json" --wait --timeout 120
kcase start-agent -- start agent --wait --timeout 300
kcase inspect-agent -- inspect --json agent
RUN_ID_1="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("currentRunId") or "")' "$EVIDENCE/cases/inspect-agent.out")"

call() {  # NAME BODY [PORT] [PATH]: POST from the guest, via busybox wget
  local port="${3:-80}" path="${4:-/v1/chat/completions}"
  gx "$1" agent "wget -q -T 8 -O - --header 'Content-Type: application/json' --post-data '$2' \
    http://openai.broker.koala.internal:$port$path 2>&1; echo \" exit=\$?\""
}
gx env agent 'env | grep -E "^OPENAI_" | sort'
# B01A2b1 (#183): only the answers, each name with its address. busybox prints
# the A and AAAA sections in the order they arrive, so the last three lines
# often missed the A record; the server's own address is left out.
gx dns agent "nslookup openai.broker.koala.internal 2>&1 | grep -A1 '^Name:'"
call chat-1 '{"model":"model-a","marker":"m-b01a2b-one"}'
call reflect '{"model":"model-a","fixture":"reflect"}'
call model-b '{"model":"model-b"}'
call port-443 '{"model":"model-a"}' 443
call port-8080 '{"model":"model-a"}' 8080
gx internet agent 'wget -q -T 4 -O /dev/null http://1.0.0.1/ && echo reached || echo denied'
gx secrets agent '[ -e /run/secrets ] && ls -la /run/secrets || echo no-run-secrets'

# Host observations: the broker process, its sandbox, no listener.
BPID1="$(broker_pid)"; echo "$BPID1" >"$EVIDENCE/broker/pid-1.txt"
python3 -c 'import ctypes,sys; l=ctypes.CDLL(None); l.sandbox_check.argtypes=[ctypes.c_int,ctypes.c_char_p,ctypes.c_int]; print(l.sandbox_check(int(sys.argv[1]),None,0))' "$BPID1" \
  >"$EVIDENCE/broker/sandbox-check.txt" 2>&1 || true
lsof -nP -a -p "$BPID1" -i >"$EVIDENCE/broker/lsof-inet.txt" 2>&1 || true
ps -E -ww -o pid=,command= -p "$BPID1" >"$EVIDENCE/broker/ps-env.txt" 2>&1 || true

# Broker crash: SIGKILL, then the same VM run calls again (no restart).
[[ -n "$BPID1" ]] && kill -9 "$BPID1" || true; date +%s >"$EVIDENCE/broker/killed-at.txt"
sleep 6   # the manager's network tick (2 s) restarts it with backoff
BPID2="$(broker_pid)"; echo "$BPID2" >"$EVIDENCE/broker/pid-2.txt"
call chat-after-kill '{"model":"model-a","marker":"m-b01a2b-two"}'
kcase inspect-agent-2 -- inspect --json agent

# Attach refusal: an unknown policy fails the start with GRANT_REQUIRED.
kcase create-refused -- create -f "$RUN/refused.json" --wait --timeout 120
kcase start-refused -- start refused --wait --timeout 120
kcase inspect-refused -- inspect --json refused

# Stop/start: detach, then attach a new run.
kcase stop-agent -- stop agent --wait --timeout 300
kcase start-agent-2 -- start agent --wait --timeout 300
call chat-after-restart '{"model":"model-a","marker":"m-b01a2b-three"}'
gx env-2 agent 'env | grep -E "^OPENAI_" | sort'

# Teardown, then the canary scan (before the keychain item is deleted).
kcase stop-agent-final -- stop agent --wait --timeout 300
ps -axww -o args >"$RUN/ps.txt"
cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" \( -name 'koala*' -o -name '*broker*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
kcase credential-rm -- credential rm "$ACCOUNT"
kcase credential-inspect-after -- credential inspect "$ACCOUNT" --json
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-after-rm.txt" \
  || echo absent >"$EVIDENCE/keychain-after-rm.txt"
kcase rm-agent -- rm agent --wait --timeout 120
kcase rm-refused -- rm refused --wait --timeout 120
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
pgrep -f -- "$BROKER_BIN" >"$EVIDENCE/broker/pids-final.txt" || true
echo "$RUN_ID_1" >"$EVIDENCE/cases/run-id-1.txt"
CANARY_FILE="$PRIV/canary" python3 "$SCRIPT_DIR/validate_b01a2b.py" scan "$EVIDENCE" "$RUN/roots" "$RUN/rt" "$RUN/ps.txt" \
  "$EVIDENCE/crash-reports.txt" >"$EVIDENCE/canary-scan.json"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_b01a2b.py" check "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
if [[ -z "${KOALA_B01A2B_FAST:-}" ]]; then
  swift test --disable-sandbox --disable-automatic-resolution --no-parallel --scratch-path "$BUILD" 2>&1 \
    | tee "$EVIDENCE/full-swift-test.txt" | tail -3
fi
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
