#!/bin/bash
# C09F2: S02B4's sequence, a regression for reaping after a crash. A networked lean service VM; its
# koala-net killed (the run goes Degraded, NETWORK_HELPER_LOST); a manager
# SIGKILL and `system start`; then `system stop --stop-vms`. Records the VM
# state, the run's worker process and the command results at every step,
# to find why a worker could be left behind.
#
#   test-c09f2.sh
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
EVIDENCE="$ROOT/.artifacts/c09f2/evidence/$STAMP"
BUILD="${KOALA_C09F2_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-c09f2-$TAG"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c09f2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c09f2/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "evidence: $EVIDENCE"
INSTALLED=""; REGISTRY_PID=""; UPSTREAM_PID=""; HOLDER_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  for pid in "$REGISTRY_PID" "$UPSTREAM_PID" "$HOLDER_PID"; do [[ -n "$pid" ]] && kill "$pid" >/dev/null 2>&1 || true; done
  pkill -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

# --- Build: production binaries, the sandboxed extractor, guest tools (as B01A2b).
for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor koala-broker; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tail -1 >>"$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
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
  --tag koala-c09f2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-c09f2-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-c09f2-$TAG" koala-c09f2-guest-builder >/dev/null
docker cp "koala-c09f2-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-c09f2-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-c09f2-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("c09f2-unused-" + secrets.token_hex(8))' "$RUN/registry-password"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$RUN/registry-audit.jsonl" \
  --password-file "$RUN/registry-password" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"

python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$BROKER_BIN" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]; c["networkHelper"] = sys.argv[3]
c["brokerHelper"] = sys.argv[4]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
# The broker's upstream: plain HTTP on loopback, auth none (no credential).
cat >"$RUN/upstream.py" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"hello-from-upstream\n" if self.path == "/hello" else b"nope\n"
        self.send_response(200 if self.path == "/hello" else 404)
        self.send_header("Content-Type", "text/plain"); self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
server = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(server.server_port)); server.serve_forever()
PY
python3 "$RUN/upstream.py" "$RUN/upstream.port" >/dev/null 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
STATE_ROOT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["stateRoot"])' "$RUN/manager.json")"
mkdir -p -m 700 "$STATE_ROOT/broker/policies"
python3 - "$STATE_ROOT/broker/policies/c09f2-up.json" "$(cat "$RUN/upstream.port")" <<'PY'
import json, os, sys
path, port = sys.argv[1:3]
policy = {"version": 1, "name": "c09f2-up", "upstream": {"origin": f"http://127.0.0.1:{port}"},
  "auth": {"scheme": "none"}, "rules": [{"method": "GET", "path": "/hello"}],
  "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
  "body": {"maxKiB": 1, "contentTypes": ["application/json"]},
  "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 1, "timeoutSeconds": 10, "idleSeconds": 10}}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(policy).encode()); os.close(fd)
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
ID='echo uid=$(busybox id -u) gid=$(busybox id -g) HOME=${HOME:-unset}'
gx() {  # NAME VM [EXEC OPTIONS...] (runs $ID; no retry since C09F2)
  local name="$1" vm="$2"; shift 2
  set +e; K exec "$@" "$vm" -- /bin/sh -c "$ID" </dev/null >"$EVIDENCE/guest/$name.out" 2>"$EVIDENCE/guest/$name.err"
  echo $? >"$EVIDENCE/guest/$name.exit"; set -e
}
kstop() {  # NAME VM (no retry: C09F2 fixed the CONFLICT race)
  kcase "$1" -- stop "$2" --wait --timeout 300
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1

# KOALA_C09F2_PROFILE=full: S02B4's original attacker (the catalog full image, environment mode).
python3 - "$RUN" "$REGISTRY" "${KOALA_C09F2_PROFILE:-lean}" <<'PY'
import json, sys
run, registry, profile = sys.argv[1:4]
serve = ["/bin/sh", "-c", "mkdir -p /tmp/w && echo ok >/tmp/w/ok && exec busybox httpd -f -p 8080 -h /tmp/w"]
if profile == "full":
    spec = {"name": "atk", "mode": "environment",
            "image": {"kind": "catalog", "reference": "fixture-full", "platform": "linux/arm64"},
            "network": {"internet": True, "allow": [], "publish": []}}
else:
    spec = {"name": "atk", "mode": "service", "profile": "lean",
            "image": {"kind": "oci", "reference": f"{registry}/tools/busybox:v1", "platform": "linux/arm64"},
            "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024}, "process": {"arguments": serve},
            "network": {"internet": True, "allow": [], "publish": [{"protocol": "tcp", "hostPort": 0, "guestPort": 8080}]},
            "shares": [], "volumes": [], "secrets": []}
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": spec}, open(f"{run}/atk.json", "w"), indent=2)
PY
kcase create -- create -f "$RUN/atk.json" --wait --timeout 120
kcase start -- start atk --wait --timeout 900
observe() {  # STEP: the VM, the worker and the helpers, as seen at this step
  { echo "== $1 $(date -u +%H:%M:%S)"
    { K inspect --json atk 2>&1 || true; } | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); print("state", d.get("observedState"), "run", d.get("currentRunId"), "lastFailure", d.get("lastFailure"))
except Exception as e: print("inspect failed", e)'
    echo "workers: $( { pgrep -f -- "--run-dir $RUN/rt/" || true; } | tr '\n' ' ')"
    echo "helpers: $( { pgrep -f "$RUN/KoalaNet.app/Contents/MacOS/koala-net" || true; } | tr '\n' ' ')"
    echo "manager: $(launchctl print "$JOB" 2>/dev/null | awk '/^\tpid = /{print $3}')"
  } >>"$EVIDENCE/observations.txt" 2>&1
}
sleep 2; observe started
pkill -f "$RUN/KoalaNet.app/Contents/MacOS/koala-net" || true
for _ in $(seq 40); do K inspect --json atk 2>/dev/null | grep -q '"Degraded"' && break; sleep 0.25; done
observe helper-killed
OLD_PID="$(launchctl print "$JOB" | awk '/^\tpid = /{print $3}')"
launchctl kill SIGKILL "$JOB"
for _ in $(seq 50); do kill -0 "$OLD_PID" 2>/dev/null || break; sleep 0.1; done
observe manager-killed
K system start --timeout 120 >"$EVIDENCE/cases/system-start-2.out" 2>&1 || true
sleep 4; observe restarted
set +e
K system stop --stop-vms --timeout 120 >"$EVIDENCE/cases/system-stop.out" 2>&1; echo $? >"$EVIDENCE/cases/system-stop.exit"
set -e
sleep 2; observe system-stopped
# Clean up whatever is left: a fresh manager, then stop and remove.
K system start --timeout 120 >/dev/null 2>&1 || true
observe cleanup-start
kcase stop-final -- stop atk --wait --timeout 300
kcase rm -- rm atk --wait --timeout 120
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/toolchain.txt" \( -name 'koala*' -o -name 'Koala*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_c09f2.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
if [[ -z "${KOALA_C09F2_FAST:-}" ]]; then
  swift test --disable-sandbox --disable-automatic-resolution --no-parallel --scratch-path "$BUILD" 2>&1 \
    | tee "$EVIDENCE/full-swift-test.txt" | tail -3
fi
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
