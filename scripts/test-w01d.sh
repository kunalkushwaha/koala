#!/bin/bash
# W01D: full-profile executions in systemd's namespaces, through the launchd
# production manager: systemctl, the PID namespace, volumes and shares,
# exec semantics (pipes, PTY, signals, cancellation, USR2 escalation,
# timeouts) and a broker restart under a running execution.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w01d/evidence/$STAMP"
BUILD="${KOALA_W01D_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w01d-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w01d/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w01d/swiftpm-module-cache"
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
  --tag koala-w01d-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w01d-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w01d-${TOKEN:0:8}" koala-w01d-guest-builder >/dev/null
docker cp "koala-w01d-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w01d-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w01d-${TOKEN:0:8}" >/dev/null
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
kcase() {  # NAME [stdin-file] -- ARGS...
  local name="$1"; shift; local input=/dev/null
  if [[ "$1" != "--" ]]; then input="$1"; shift; fi; shift
  set +e; K "$@" <"$input" >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
exec_id() { sed -n 's/^execution //p' "$EVIDENCE/cases/$1.err" | head -1; }
mkdir -p "$EVIDENCE/cases" "$RUN/src"
SRC="$(cd "$RUN/src" && pwd -P)"
echo "src-v1" >"$SRC/readme.txt"
cli start system start --timeout 120
kcase volume-create -- volume create w01d-data --size 256MiB --wait --timeout 120
kcase create -- create dev --catalog fixture-full --volume w01d-data:/data --mount "$SRC:/src:ro" --wait --timeout 300
kcase start -- start dev --wait --timeout 900

# AC1: systemd's namespaces.
kcase systemd -- exec dev -- /bin/sh -c 'systemctl is-system-running --wait; systemctl --failed --no-legend --plain | head -20'
kcase units -- exec dev -- systemctl is-active docker containerd
kcase pidns -- exec dev -- /bin/sh -c 'a=$(readlink /proc/self/ns/pid); b=$(readlink /proc/1/ns/pid); echo "$a $b"; [ "$a" = "$b" ] && echo same-pid-ns; cat /proc/self/cgroup'
kcase journal -- exec dev -- journalctl --no-pager -n 3 -u docker

# AC2: the control container's mounts, and system processes by PID.
kcase volume -- exec dev -- /bin/sh -c 'echo w01d-42 >/data/state && cat /data/state && cat /src/readme.txt'
kcase ro -- exec dev -- /bin/sh -c 'if echo x >/src/x 2>/dev/null; then echo wrote; exit 9; fi; echo refused'
kcase kill-system -- exec dev -- /bin/sh -c 'p=$(pidof dockerd) && kill -0 $p && echo signalled-$p'

# AC3: exec semantics.
kcase binary -- exec --result-file "$EVIDENCE/cases/binary.result.json" dev -- /bin/sh -c 'printf "\000\001\377\376abc\033[2J\n"; printf "ERR\000X\n" >&2; exit 7'
printf 'hello\nworld\n' >"$RUN/stdin.txt"
kcase stdin "$RUN/stdin.txt" -- exec -i dev -- /bin/sh -c 'cat | tr a-z A-Z'
kcase identity -- exec --env W01D_A=one --workdir /tmp --user 65534:65534 dev -- /bin/sh -c 'echo "$W01D_A $(pwd) $(id -u):$(id -g)"'
kcase start-failed -- exec dev -- /nonexistent/w01d
kcase start-failed-inspect -- execution inspect --json "$(exec_id start-failed)"
kcase signal -- exec dev -- /bin/sh -c 'kill -TERM $$'

# AC4: timeout, Ctrl-C cancellation, USR2 escalation, a broker restart.
kcase timeout -- exec --timeout 2 dev -- /bin/sh -c 'sleep 30'
cancel_case() {  # NAME SCRIPT: Ctrl-C (SIGINT to koala) once the workload has started
  "$KOALA" --socket "$SOCK" exec dev -- /bin/sh -c "$2" </dev/null >"$EVIDENCE/cases/$1.out" 2>"$EVIDENCE/cases/$1.err" &
  local pid=$!
  for _ in $(seq 150); do grep -q started "$EVIDENCE/cases/$1.out" 2>/dev/null && break; sleep 0.1; done
  kill -INT "$pid"
  set +e; wait "$pid"; echo $? >"$EVIDENCE/cases/$1.exit"; set -e
  kcase "$1-inspect" -- execution inspect --json "$(exec_id "$1")"
}
cancel_case cancel 'echo started; sleep 60'
# The group ignores TERM, so only the USR2 escalation (SIGKILL of the group) ends it.
cancel_case escalate 'trap "" TERM INT; echo started; sleep 60'
find "$RUN/rt" -name worker.stderr -exec cp {} "$EVIDENCE/worker-after-escalate.stderr" \; 2>/dev/null || true
kcase escalate-left -- exec dev -- /bin/sh -c 'ps -eo args | grep -c "[s]leep 60" || true'
kcase broker-before -- exec dev -- systemctl show -p MainPID --value koala-host-exec
# SIGTERM detaches an attached exec (pipes mode); the execution runs on.
"$KOALA" --socket "$SOCK" exec dev -- /bin/sh -c 'echo long-started; sleep 8; echo survived; exit 3' </dev/null \
  >"$EVIDENCE/cases/long.out" 2>"$EVIDENCE/cases/long.err" &
LONG_PID=$!
for _ in $(seq 150); do grep -q long-started "$EVIDENCE/cases/long.out" 2>/dev/null && break; sleep 0.1; done
kill -TERM "$LONG_PID" 2>/dev/null || true; set +e; wait "$LONG_PID"; echo $? >"$EVIDENCE/cases/long.exit"; set -e
LONG_EXEC="$(exec_id long)"
kcase broker-restart -- exec --timeout 60 dev -- systemctl restart koala-host-exec
kcase broker-after -- exec dev -- systemctl show -p MainPID --value koala-host-exec
kcase long-attach -- attach --no-stdin "$LONG_EXEC"

# AC5: a PTY: a controlling terminal, and Ctrl-C to a foreground sleep.
python3 - "$KOALA" "$SOCK" "$EVIDENCE/cases" <<'PY'
import json, os, pty, select, sys, time
koala, sock, out = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.execv(koala, [koala, "--socket", sock, "exec", "-it", "dev", "--", "/bin/sh"])
buffer = b""
def send(data):
    try: os.write(fd, data)
    except OSError: pass
def read_until(pattern, seconds):
    global buffer
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.2)[0]:
            try: chunk = os.read(fd, 4096)
            except OSError: return False
            if not chunk: return False
            buffer += chunk
        if pattern in buffer: return True
    return False
steps = []
steps.append(read_until(b"execution ", 30))
send(b"[ -t 0 ] && [ -t 1 ] && echo is-a-$((6*7)); tty\r"); steps.append(read_until(b"is-a-42", 20))
send(b"sleep 30\r"); time.sleep(1.5)
send(b"\x03"); time.sleep(0.5)
send(b"echo after-$?\r"); steps.append(read_until(b"after-130", 10))
send(b"exit 4\r"); read_until(b"\x00never", 3)
_, status = os.waitpid(pid, 0)
json.dump({"steps": steps, "exit": os.WEXITSTATUS(status) if os.WIFEXITED(status) else -1,
           "output": buffer.decode(errors="replace")}, open(f"{out}/pty.json", "w"), indent=2)
PY

kcase stop -- stop dev --wait --timeout 300
kcase rm -- rm dev --wait --timeout 120
kcase volume-rm -- volume rm w01d-data --wait --timeout 120
kcase list-final -- list --json
find "$RUN/rt" -name worker.stderr -exec cp {} "$EVIDENCE/worker.stderr" \; 2>/dev/null || true
cli stop-final system stop --stop-vms --timeout 300
cp -R "$RUN/roots/state" "$EVIDENCE/state" 2>/dev/null || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
python3 "$SCRIPT_DIR/validate_w01d.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W01D_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
