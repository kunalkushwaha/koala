#!/bin/bash
# W09B2: the persistent lean localhost service journey through the launchd
# production manager: a service VM with publication, RO/RW shares and a named
# volume; logs/console/stats/exec/cp; a manager SIGKILL; the stopped-only
# network edit with `koala update`; volume data across VM removal.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w09b2/evidence/$STAMP"
BUILD="${KOALA_W09B2_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w09b2-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09b2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09b2/swiftpm-module-cache"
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
  --tag koala-w09b2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w09b2-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w09b2-${TOKEN:0:8}" koala-w09b2-guest-builder >/dev/null
docker cp "koala-w09b2-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w09b2-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w09b2-${TOKEN:0:8}" >/dev/null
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

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
fetch() {  # NAME: GET / from every published listener of `web` into cases/NAME.json
  K inspect --json "${2:-web}" >"$EVIDENCE/cases/$1-inspect.json"
  python3 - "$EVIDENCE/cases/$1-inspect.json" "$EVIDENCE/cases/$1.json" "${HOST_LAN:-}" <<'PY'
import json, socket, sys, time
inspect, out, lan = sys.argv[1:4]
results = []
for entry in json.load(open(inspect))["network"]["published"]:
    host = entry["hostAddress"] if entry["hostAddress"] != "0.0.0.0" else (lan or None)
    reply = "no-lan-address"
    for _ in range(40):
        if not host: break
        try:
            with socket.create_connection((host, entry["hostPort"]), timeout=3) as s:
                s.sendall(b"GET /index.html HTTP/1.0\r\n\r\n"); data = b""
                while chunk := s.recv(4096): data += chunk
            reply = data.split(b"\r\n\r\n", 1)[-1].decode(errors="replace")
            if "site-v1" in reply: break
        except OSError as error:
            reply = str(error)
        time.sleep(0.5)
    results.append({**entry, "target": host, "reply": reply})
json.dump(results, open(out, "w"), indent=2)
PY
}
IMAGE="$REGISTRY/tools/busybox:v1"
HOST_LAN="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
echo "${HOST_LAN:-none}" >"$EVIDENCE/host-lan.txt"
mkdir -p "$EVIDENCE/cases" "$RUN/site" "$RUN/out"
SITE="$(cd "$RUN/site" && pwd -P)"; OUT="$(cd "$RUN/out" && pwd -P)"
echo "site-v1" >"$SITE/index.html"
cli start system start --timeout 120

# 1-3: volume, service by file, start, the page through the loopback publication.
python3 - "$RUN/web.json" "$IMAGE" "$SITE" "$OUT" <<'PY'
import json, sys
path, image, site, out = sys.argv[1:5]
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": "web", "mode": "service", "profile": "lean",
    "image": {"kind": "oci", "reference": image, "platform": "linux/arm64"},
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/busybox", "httpd", "-f", "-p", "8080", "-h", "/srv"]},
    "network": {"internet": False, "allow": [],
                "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}]},
    "shares": [{"source": site, "destination": "/srv", "readOnly": True},
               {"source": out, "destination": "/out", "readOnly": False}],
    "volumes": [{"name": "site-data", "destination": "/data", "readOnly": False}],
    "secrets": []}}, open(path, "w"), indent=2)
PY
cp "$RUN/web.json" "$EVIDENCE/cases/web.json"
kcase volume-create -- volume create site-data --size 256MiB --wait --timeout 120
kcase create -- create -f "$RUN/web.json" --wait --timeout 120
kcase start -- start web --wait --timeout 300
fetch page-1

# 4: everyday use.
kcase exec-write -- exec web -- /bin/sh -c 'echo visits-42 >/data/visits && echo report-ok >/out/report.txt && cat /data/visits'
cat "$OUT/report.txt" >"$EVIDENCE/cases/host-report.txt" 2>/dev/null || true
kcase exec-ro -- exec web -- /bin/sh -c 'if echo x >/srv/x 2>/dev/null; then echo wrote; exit 9; fi; echo refused'
kcase logs-primary -- logs web
kcase console -- console web
kcase stats -- stats --json web
kcase cp-out -- cp web:/data/visits "$RUN/visits.txt"
cat "$RUN/visits.txt" >"$EVIDENCE/cases/cp-out.host" 2>/dev/null || true

# 5: a detached exec across a manager SIGKILL.
"$KOALA" --socket "$SOCK" exec web -- /bin/sh -c 'echo long-started; sleep 12; echo long-done; exit 6' </dev/null \
  >"$EVIDENCE/cases/long.out" 2>"$EVIDENCE/cases/long.err" &
LONG_PID=$!
for _ in $(seq 100); do grep -q long-started "$EVIDENCE/cases/long.out" 2>/dev/null && break; sleep 0.2; done
kill -TERM "$LONG_PID"; set +e; wait "$LONG_PID"; echo $? >"$EVIDENCE/cases/long.exit"; set -e
LONG_EXEC="$(sed -n 's/^execution //p' "$EVIDENCE/cases/long.err" | head -1)"
launchctl kill SIGKILL "$JOB"; sleep 2
cli restart system start --timeout 120
fetch page-2
kcase long-attach -- attach --no-stdin "$LONG_EXEC"
kcase logs-after -- logs web
kcase stats-after -- stats --json web
kcase exec-after -- exec web -- /bin/sh -c 'cat /data/visits'
kcase cp-after -- cp web:/data/visits "$RUN/visits-after.txt"
cat "$RUN/visits-after.txt" >"$EVIDENCE/cases/cp-after.host" 2>/dev/null || true

# 6: the stopped-only network edit.
K inspect --export web >"$RUN/web-export.json"
cp "$RUN/web-export.json" "$EVIDENCE/cases/web-export.json"
python3 - "$RUN/web-export.json" "$RUN/web-edited.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
doc["spec"]["network"]["publish"].append({"protocol": "tcp", "hostAddress": "0.0.0.0", "hostPort": 0,
                                          "guestPort": 8080, "scope": "lan"})
json.dump(doc, open(sys.argv[2], "w"), indent=2)
PY
kcase update-running -- update web -f "$RUN/web-edited.json" --wait --timeout 60
kcase inspect-unchanged -- inspect --json web
kcase stop -- stop web --wait --timeout 300
kcase update-stopped -- update web -f "$RUN/web-edited.json" --wait --timeout 60
kcase start-2 -- start web --wait --timeout 300
fetch page-3

# 7: volume data outlives the VM.
kcase stop-2 -- stop web --wait --timeout 300
kcase rm -- rm web --wait --timeout 120
python3 - "$RUN/web.json" "$RUN/web2.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1])); spec = doc["spec"]
spec["name"] = "web2"; spec["mode"] = "environment"; spec.pop("process"); spec["network"]["publish"] = []
spec["shares"] = []
json.dump(doc, open(sys.argv[2], "w"), indent=2)
PY
kcase create-2 -- create -f "$RUN/web2.json" --wait --timeout 120
kcase start-web2 -- start web2 --wait --timeout 300
kcase read-volume -- exec web2 -- /bin/sh -c 'cat /data/visits'
kcase stop-web2 -- stop web2 --wait --timeout 300
kcase rm-web2 -- rm web2 --wait --timeout 120
kcase volume-rm -- volume rm site-data --wait --timeout 120
kcase list-final -- list --json
kcase volumes-final -- volume list --json

cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
python3 "$SCRIPT_DIR/validate_w09b2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09B2_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
