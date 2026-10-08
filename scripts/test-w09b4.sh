#!/bin/bash
# W09B4: an agent workload on the launchd production manager: a granted host
# service only, a login-keychain secret delivered only where granted, terminal
# and pipeline bytes, registry login/pull/logout with a canary password, and
# canary scans; every Keychain item is removed and the removal verified.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w09b4/evidence/$STAMP"
BUILD="${KOALA_W09B4_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w09b4-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09b4/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09b4/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
INSTALLED=""
REGISTRY_PID=""
SECRET_NAME=""; LOGIN_FILE=""
keychain_leftovers() {  # prints any Koala keychain item this run created
  [[ -n "$SECRET_NAME" ]] && security find-generic-password -s dev.koala.guest-secret.v1 -a "$SECRET_NAME" >/dev/null 2>&1 \
    && echo "secret $SECRET_NAME"
  if [[ -n "$LOGIN_FILE" && -s "$LOGIN_FILE" ]]; then
    security find-generic-password -s dev.koala.registry.v1 -a "$(cat "$LOGIN_FILE")" >/dev/null 2>&1 \
      && echo "registry-login $(cat "$LOGIN_FILE")"
  fi
  return 0
}
cleanup() {
  # Keychain canaries first, through the manager while it runs, then directly.
  if [[ -n "$INSTALLED" && -n "$SECRET_NAME" ]]; then
    "$KOALA" --socket "$SOCK" secret rm "$SECRET_NAME" >/dev/null 2>&1 || true
    [[ -s "$LOGIN_FILE" ]] && "$KOALA" --socket "$SOCK" registry logout "$(cat "$LOGIN_FILE")" >/dev/null 2>&1 || true
  fi
  [[ -n "$SECRET_NAME" ]] && security delete-generic-password -s dev.koala.guest-secret.v1 -a "$SECRET_NAME" >/dev/null 2>&1 || true
  [[ -s "${LOGIN_FILE:-}" ]] && security delete-generic-password -s dev.koala.registry.v1 -a "$(cat "$LOGIN_FILE")" >/dev/null 2>&1 || true
  local left; left="$(keychain_leftovers)"
  if [[ -n "$left" ]]; then echo "W09B4: KEYCHAIN ITEMS REMAIN: $left" >&2; echo "$left" >"$EVIDENCE/keychain-leftovers.txt"; fi
  if [[ -n "$INSTALLED" ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/granted.port" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/ungranted.port" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "-F $EVIDENCE/launchd-manager.log" >/dev/null 2>&1 || true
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
  --tag koala-w09b4-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w09b4-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w09b4-${TOKEN:0:8}" koala-w09b4-guest-builder >/dev/null
docker cp "koala-w09b4-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w09b4-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w09b4-${TOKEN:0:8}" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# Local test registry (C04 fixture) pinned by leaf certificate.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
# Canaries: random per run, kept outside the evidence (which is scanned).
TAG="${TOKEN:0:8}"
SECRET_NAME="w09b4-$TAG"; LOGIN_FILE="$RUN/login-id"
python3 - "$RUN" <<'PY'
import os, secrets, sys
run = sys.argv[1]
open(os.path.join(run, "secret-value"), "w").write("w09b4-secret-" + secrets.token_hex(16))
open(os.path.join(run, "registry-password"), "w").write("w09b4-regpass-" + secrets.token_hex(16))
PY
chmod 600 "$RUN/secret-value" "$RUN/registry-password"
# The fixture's own audit logs Authorization headers: it stays outside the
# evidence, which keeps a redacted copy.
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$RUN/registry-audit.jsonl" \
  --password-file "$RUN/registry-password" \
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
kcase() {  # NAME [stdin-file] -- ARGS...
  local name="$1"; shift; local input=/dev/null
  if [[ "$1" != "--" ]]; then input="$1"; shift; fi; shift
  set +e; K "$@" <"$input" >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
mkdir -p "$EVIDENCE/cases"

# Task-owned host services: the granted one (loopback) and an ungranted one
# (all interfaces), each recording every request it receives.
host_service() {  # NAME BIND
  PYTHONDONTWRITEBYTECODE=1 python3 - "$1" "$2" "$RUN/$1.port" "$EVIDENCE/$1.jsonl" <<'PY' &
import http.server, json, sys, time
name, bind, port_file, log = sys.argv[1:5]
class Handler(http.server.BaseHTTPRequestHandler):
    def record(self, body):
        with open(log, "a") as f:
            f.write(json.dumps({"at": time.time(), "method": self.command, "path": self.path,
                                "peer": self.client_address[0], "body": body}) + "\n")
    def do_GET(self):
        self.record(""); data = b"task-42" if self.path == "/task" else b"ok"
        self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode(errors="replace")
        self.record(body); data = b"recorded"
        self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def log_message(self, *args): pass
server = http.server.ThreadingHTTPServer((bind, 0), Handler)
open(port_file, "w").write(str(server.server_port))
server.serve_forever()
PY
}
: >"$EVIDENCE/granted.jsonl"; : >"$EVIDENCE/ungranted.jsonl"
host_service granted 127.0.0.1; host_service ungranted 0.0.0.0
for _ in $(seq 50); do [[ -s "$RUN/granted.port" && -s "$RUN/ungranted.port" ]] && break; sleep 0.1; done
PORT="$(cat "$RUN/granted.port")"; OTHER_PORT="$(cat "$RUN/ungranted.port")"
HOST_LAN="$(ipconfig getifaddr en7 2>/dev/null || ipconfig getifaddr en0 2>/dev/null || true)"
echo "${HOST_LAN:-none}" >"$EVIDENCE/host-lan.txt"
SECRET_SHA="$(shasum -a 256 <"$RUN/secret-value" | cut -d' ' -f1)"; echo "$SECRET_SHA" >"$EVIDENCE/secret-sha256.txt"

cli start system start --timeout 120
for _ in $(seq 300); do [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 1 ]] && break; sleep 1; done

# 1. The secret, from stdin, into the login keychain.
kcase secret-set "$RUN/secret-value" -- secret set "$SECRET_NAME" --value-stdin --json
kcase secret-inspect -- secret inspect "$SECRET_NAME" --json

# 3. The agent (granted host service, the secret as a file and a variable)
#    and a second VM without either.
python3 - "$RUN" "$REGISTRY/tools/busybox:v1" "$PORT" "$SECRET_NAME" <<'PY'
import json, sys
run, image, port, secret = sys.argv[1:5]
def doc(name, allow, secrets):
    return {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
        "name": name, "mode": "environment", "profile": "lean",
        "image": {"kind": "oci", "reference": image, "platform": "linux/arm64"},
        "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
        "network": {"internet": False, "allow": allow, "publish": []},
        "shares": [], "volumes": [], "secrets": secrets}}
json.dump(doc("agent", [{"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [int(port)]}],
              [{"name": secret, "mode": "file", "destination": "/run/secrets/agent-token"},
               {"name": secret, "mode": "environment", "variable": "AGENT_TOKEN"}]),
          open(f"{run}/agent.json", "w"), indent=2)
json.dump(doc("other", [], []), open(f"{run}/other.json", "w"), indent=2)
PY
cp "$RUN/agent.json" "$EVIDENCE/cases/agent.json"
kcase create-agent -- create -f "$RUN/agent.json" --wait --timeout 120
kcase start-agent -- start agent --wait --timeout 300
kcase create-other -- create -f "$RUN/other.json" --wait --timeout 120
kcase start-other -- start other --wait --timeout 300

kcase agent-run -- exec agent -- /bin/sh -c "set -e
t=\$(wget -q -T 5 -O - http://host-1.koala.internal:$PORT/task)
f=\$(sha256sum /run/secrets/agent-token | cut -d' ' -f1)
e=\$(printf %s \"\$AGENT_TOKEN\" | sha256sum | cut -d' ' -f1)
wget -q -T 5 -O - --post-data \"task=\$t&file=\$f&env=\$e\" http://host-1.koala.internal:$PORT/result; echo
echo \"task=\$t file=\$f env=\$e\""
# Process arguments while the VMs run (kept outside the evidence; only the scan result is kept).
ps -axww -o args >"$RUN/ps.txt"

# 4. Denials: the internet, an ungranted port (via the alias), the host's LAN address.
probe_url() { echo "wget -q -T 4 -O /dev/null $1 && echo reached || echo denied"; }
kcase deny-internet -- exec agent -- /bin/sh -c "$(probe_url http://1.0.0.1/)"
kcase deny-port -- exec agent -- /bin/sh -c "$(probe_url "http://host-1.koala.internal:$OTHER_PORT/")"
kcase deny-lan -- exec agent -- /bin/sh -c "$(probe_url "http://${HOST_LAN:-192.0.2.1}:$OTHER_PORT/")"

# 5. Delivery only where granted.
kcase other-secret -- exec other -- /bin/sh -c '[ -e /run/secrets/agent-token ] && echo file-present || echo file-absent; [ -n "${AGENT_TOKEN:-}" ] && echo env-present || echo env-absent'

# 6. Terminal and pipeline bytes.
kcase pipes -- exec agent -- /bin/sh -c 'printf "OUT\033[31mred\000\001\n"; printf "ERR\033[0m\002\n" >&2; exit 4'
python3 - "$KOALA" "$SOCK" "$EVIDENCE/cases/pty.json" <<'PY'
import json, os, pty, select, sys, time
koala, sock, out = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.execv(koala, [koala, "--socket", sock, "exec", "-t", "agent", "--", "/bin/sh", "-c",
                     'printf "OUT\\033[31mred\\n"; printf "ERR\\033[0m\\n" >&2; exit 3'])
data = b""; end = time.time() + 30
while time.time() < end:
    if select.select([fd], [], [], 0.2)[0]:
        try: chunk = os.read(fd, 4096)
        except OSError: break
        if not chunk: break
        data += chunk
_, status = os.waitpid(pid, 0)
json.dump({"exit": os.WEXITSTATUS(status) if os.WIFEXITED(status) else -1, "output": data.decode(errors="replace")},
          open(out, "w"), indent=2)
PY

# 7. Registry: login with the canary password, a private pull, logout, the pull refused.
kcase registry-login "$RUN/registry-password" -- registry login "$REGISTRY" --username developer --password-stdin --json
python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["id"])' "$EVIDENCE/cases/registry-login.out" >"$LOGIN_FILE" 2>/dev/null \
  || sed -n 's/.*registry login \([0-9a-f-]\{36\}\)$/\1/p' "$EVIDENCE/cases/registry-login.err" | head -1 >"$LOGIN_FILE"
LOGIN="$(cat "$LOGIN_FILE")"; echo "$LOGIN" >"$EVIDENCE/cases/registry-login.id"
security find-generic-password -s dev.koala.registry.v1 -a "$LOGIN" >/dev/null 2>&1 && echo present >"$EVIDENCE/cases/keychain-login-during.txt" || echo absent >"$EVIDENCE/cases/keychain-login-during.txt"
security find-generic-password -s dev.koala.guest-secret.v1 -a "$SECRET_NAME" >/dev/null 2>&1 && echo present >"$EVIDENCE/cases/keychain-secret-during.txt" || echo absent >"$EVIDENCE/cases/keychain-secret-during.txt"
kcase pull-private -- image pull "$REGISTRY/private/busybox:v1" --registry-login "$LOGIN" --wait --timeout 120
kcase registry-logout -- registry logout "$LOGIN"
kcase pull-after-logout -- image pull "$REGISTRY/private/busybox:v1" --registry-login "$LOGIN" --wait --timeout 120

# 8. Cleanup, with the keychain checked through the API and `security`.
kcase stop-agent -- stop agent --wait --timeout 300
kcase stop-other -- stop other --wait --timeout 300
kcase rm-agent -- rm agent --wait --timeout 120
kcase rm-other -- rm other --wait --timeout 120
kcase secret-rm -- secret rm "$SECRET_NAME"
kcase secret-inspect-after -- secret inspect "$SECRET_NAME" --json
keychain_leftovers >"$EVIDENCE/keychain-after.txt"
kcase list-final -- list --json
cli stop-final system stop --stop-vms --timeout 300
cp -R "$RUN/roots/state" "$EVIDENCE/state" 2>/dev/null || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true

# The registry fixture's audit, with credentials redacted.
python3 - "$RUN/registry-audit.jsonl" "$EVIDENCE/registry-audit-redacted.jsonl" <<'PY'
import json, re, sys
out = open(sys.argv[2], "w")
for line in open(sys.argv[1]):
    out.write(re.sub(r'"(Basic|Bearer) [^"]*"', r'"\1 <redacted>"', line))
PY

# 9. Canary scans (the result names files, never values).
python3 - "$RUN/secret-value" "$RUN/registry-password" "$EVIDENCE/canary-scan.json" "$EVIDENCE" "$RUN/rt" "$RUN/ps.txt" <<'PY'
import base64, json, os, sys
secret = open(sys.argv[1], "rb").read(); password = open(sys.argv[2], "rb").read()
needles = {"secret": secret, "registry-password": password,
           "registry-basic": base64.b64encode(b"developer:" + password),
           "secret-base64": base64.b64encode(secret)}
hits, scanned = [], 0
for root in sys.argv[4:6]:
    for directory, _, files in os.walk(root):
        for name in files:
            path = os.path.join(directory, name)
            try: data = open(path, "rb").read()
            except OSError: continue
            scanned += 1
            for label, needle in needles.items():
                if needle in data: hits.append({"file": os.path.relpath(path, root), "root": root, "canary": label})
ps = open(sys.argv[6], "rb").read()
for label, needle in needles.items():
    if needle in ps: hits.append({"file": "ps-arguments", "canary": label})
json.dump({"scannedFiles": scanned, "psScanned": len(ps) > 0, "hits": hits}, open(sys.argv[3], "w"), indent=2)
PY
python3 "$SCRIPT_DIR/validate_w09b4.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09B4_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
