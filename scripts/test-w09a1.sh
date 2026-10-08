#!/bin/bash
# W09A1: run, exec and attach on a real lean guest under the launchd-installed
# manager: byte-exact pipes, PTY raw bytes and detach, exit mapping, Ctrl-C
# cancel, result files, a manager restart mid-stream, and a disposable job.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w09a1/evidence/$STAMP"
BUILD="${KOALA_W09A1_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w09a1-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09a1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09a1/swiftpm-module-cache"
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
  --tag koala-w09a1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w09a1-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w09a1-${TOKEN:0:8}" koala-w09a1-guest-builder >/dev/null
docker cp "koala-w09a1-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-w09a1-${TOKEN:0:8}" >/dev/null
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

vm_id() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])'; }
K() { "$KOALA" --socket "$SOCK" "$@"; }
# Runs a koala command with stdout, stderr and the exit code captured.
kcase() {  # NAME [stdin-file] -- ARGS...
  local name="$1"; shift; local input=/dev/null
  if [[ "$1" != "--" ]]; then input="$1"; shift; fi; shift
  set +e; K "$@" <"$input" >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
mkdir -p "$EVIDENCE/cases"
cli start system start --timeout 120
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"dev","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},"network":{"internet":false}}}' "$REGISTRY" >"$RUN/dev.json"
cli create-dev create -f "$RUN/dev.json" --wait
cli start-dev start dev --wait --timeout 300
BB=/bin/busybox

# AC2: binary stdout and stderr through pipes, byte for byte, plus exit 7.
kcase binary -- exec --result-file "$EVIDENCE/cases/binary.result.json" dev -- /bin/sh -c 'printf "\000\001\377\376abc\033[2J\n"; printf "ERR\000X\n" >&2; exit 7'
stat -f '%Lp' "$EVIDENCE/cases/binary.result.json" >"$EVIDENCE/cases/binary.result.mode" 2>/dev/null || true
# stdin through pipes.
printf 'hello\nworld\n' >"$RUN/stdin.txt"
kcase stdin "$RUN/stdin.txt" -- exec -i dev -- /bin/sh -c "cat | $BB tr a-z A-Z"
# Exit mapping: signal and timeout.
kcase signal -- exec dev -- /bin/sh -c 'kill -TERM $$'
kcase timeout -- exec --timeout 2 dev -- /bin/sh -c 'sleep 30'
# --json may not share stdout with workload bytes.
kcase json-refused -- exec --json dev -- /bin/sh -c true
# Ctrl-C in pipes mode cancels once; the durable result is observed.
# The koala binary itself is backgrounded so the SIGINT reaches it.
"$KOALA" --socket "$SOCK" exec dev -- /bin/sh -c 'echo started; sleep 60' </dev/null >"$EVIDENCE/cases/cancel.out" 2>"$EVIDENCE/cases/cancel.err" &
CANCEL_PID=$!
for _ in $(seq 100); do grep -q started "$EVIDENCE/cases/cancel.out" 2>/dev/null && break; sleep 0.1; done
kill -INT "$CANCEL_PID"; sleep 0.5; kill -INT "$CANCEL_PID" 2>/dev/null || true
set +e; wait "$CANCEL_PID"; echo $? >"$EVIDENCE/cases/cancel.exit"; set -e
CANCEL_EXEC="$(sed -n 's/^execution //p' "$EVIDENCE/cases/cancel.err" | head -1)"
kcase cancel-inspect -- execution inspect --json "$CANCEL_EXEC"

# AC2: a PTY session: raw bytes, then detach by escape, then reattach and exit.
python3 - "$KOALA" "$SOCK" "$EVIDENCE/cases" <<'PY'
import json, os, pty, select, signal, sys, time
koala, sock, out = sys.argv[1:4]
def session(name, args, script):
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(koala, [koala, "--socket", sock] + args)
    log = open(f"{out}/{name}.pty", "wb"); buffer = b""
    def read_until(pattern, seconds):
        nonlocal buffer
        end = time.time() + seconds
        while time.time() < end:
            if select.select([fd], [], [], 0.2)[0]:
                try: chunk = os.read(fd, 4096)
                except OSError: return False
                if not chunk: return False
                buffer += chunk; log.write(chunk); log.flush()
            if pattern in buffer: return True
        return False
    result = {"name": name, "steps": []}
    for kind, value, wait in script:
        if kind == "expect": result["steps"].append({"expect": value.decode(errors="replace"), "ok": read_until(value, wait)})
        elif kind == "send": os.write(fd, value); result["steps"].append({"send": value.decode(errors="replace")})
        elif kind == "sleep": time.sleep(value)
    read_until(b"\x00never", 1.0)
    _, status = os.waitpid(pid, 0)
    result["exit"] = os.WEXITSTATUS(status) if os.WIFEXITED(status) else -1
    result["output"] = buffer.decode(errors="replace")
    json.dump(result, open(f"{out}/{name}.json", "w"), indent=2)
    return result
first = session("pty-detach", ["exec", "-it", "dev", "--", "/bin/sh"], [
    ("expect", b"execution ", 30), ("send", b"printf 'PTY-%s\\n' $((6*7))\r", 0),
    ("expect", b"PTY-42", 20), ("send", b"printf '\\033[31mred\\033[0m\\n'\r", 0),
    ("expect", b"\x1b[31mred\x1b[0m", 20), ("send", b"\x1d", 0), ("sleep", 0.3, 0), ("send", b"d", 0),
    ("expect", b"detached", 10)])
execution = first["output"].split("execution ")[1].split("\r")[0].split("\n")[0].strip()
open(f"{out}/pty-execution.txt", "w").write(execution)
session("pty-reattach", ["attach", execution], [
    ("send", b"echo back-$((1+1))\r", 0), ("expect", b"back-2", 20), ("send", b"exit 5\r", 0),
    ("expect", b"exited", 20)])
PY
kcase pty-inspect -- execution inspect --json "$(cat "$EVIDENCE/cases/pty-execution.txt")"

# AC1: a manager SIGKILL and restart mid-stream; the client reattaches after
# the last sequence and the output is complete, in order, with no duplicate.
"$KOALA" --socket "$SOCK" exec --result-file "$EVIDENCE/cases/stream.result.json" dev -- /bin/sh -c 'for i in $(seq 1 24); do echo line-$i; sleep 0.5; done; echo done' </dev/null >"$EVIDENCE/cases/stream.out" 2>"$EVIDENCE/cases/stream.err" &
STREAM_PID=$!
for _ in $(seq 100); do grep -q "line-4" "$EVIDENCE/cases/stream.out" 2>/dev/null && break; sleep 0.1; done
launchctl kill SIGKILL "$JOB"
sleep 2
cli restart system start --timeout 120
set +e; wait "$STREAM_PID"; echo $? >"$EVIDENCE/cases/stream.exit"; set -e

# run: a disposable job attached, and one detached then reattached.
kcase run -- run --image "$REGISTRY/tools/busybox:v1" --result-file "$EVIDENCE/cases/run.result.json" -- /bin/sh -c 'echo job-ok; exit 3'
kcase run-detach -- run --detach --json --image "$REGISTRY/tools/busybox:v1" -- /bin/sh -c 'sleep 3; echo later; exit 0'
DETACHED_EXEC="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["executionId"])' "$EVIDENCE/cases/run-detach.out")"
kcase run-attach -- attach --no-stdin --result-file "$EVIDENCE/cases/run-attach.result.json" "$DETACHED_EXEC"
kcase run-inspect -- execution inspect --json "$DETACHED_EXEC"
sleep 5
cli list-final --json list

cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
python3 "$SCRIPT_DIR/validate_w09a1.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09A1_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
