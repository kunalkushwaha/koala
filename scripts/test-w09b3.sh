#!/bin/bash
# W09B3: the full systemd/Docker environment journey through the launchd
# production manager: a fixture-full catalog VM with a volume and an RO
# share; systemd and Docker; an image imported from a cp-ed tar and run with
# no network; exec/cp/logs/stats/console; a manager SIGKILL; cleanup.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w09b3/evidence/$STAMP"
BUILD="${KOALA_W09B3_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w09b3-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09b3/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09b3/swiftpm-module-cache"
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
  --tag koala-w09b3-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w09b3-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w09b3-${TOKEN:0:8}" koala-w09b3-guest-builder >/dev/null
docker cp "koala-w09b3-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w09b3-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w09b3-${TOKEN:0:8}" >/dev/null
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
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
since() { perl -e 'printf "%.3f\n", $ARGV[1] - $ARGV[0]' "$1" "$(now)"; }
timed() {  # NAME -- ARGS...: kcase plus the command's wall-clock seconds in cases/NAME.seconds
  local name="$1" started; started="$(now)"
  kcase "$@"
  since "$started" >"$EVIDENCE/cases/$name.seconds"
}
mkdir -p "$EVIDENCE/boot"
# Readiness after a start issued at STARTED: the first exec that succeeds, and
# for the full profile the first successful `docker info`, both in seconds
# since STARTED; then systemd-analyze for that boot.
ready_probe() {  # NAME VM STARTED PROFILE
  local name="$1" vm="$2" started="$3" profile="$4"
  for _ in $(seq 600); do
    if K exec "$vm" -- /bin/sh -c true </dev/null >/dev/null 2>&1; then since "$started" >"$EVIDENCE/boot/$name.first-exec"; break; fi
    sleep 0.05
  done
  [[ "$profile" == full ]] || return 0
  for _ in $(seq 600); do
    if K exec "$vm" -- docker info </dev/null >/dev/null 2>&1; then since "$started" >"$EVIDENCE/boot/$name.docker-ready"; break; fi
    sleep 0.05
  done
  K exec "$vm" -- /bin/sh -c 'systemctl is-system-running --wait >/dev/null; systemd-analyze' </dev/null \
    >"$EVIDENCE/boot/$name.analyze" 2>&1 || true
}
# One warm cycle: a graceful stop, then a start and its readiness. With
# SAMPLE set, the manager is sampled during the start (where the time goes).
boot_cycle() {  # NAME VM PROFILE [SAMPLE]
  timed "$1-stop" -- stop "$2" --wait --timeout 300
  local started sampler=""; started="$(now)"
  if [[ -n "${4:-}" ]]; then
    sample "$(manager_pid)" 5 1 -file "$EVIDENCE/boot/$1-manager.sample" >/dev/null 2>&1 & sampler=$!
  fi
  kcase "$1-start" -- start "$2" --wait --timeout 900
  since "$started" >"$EVIDENCE/cases/$1-start.seconds"
  [[ -n "$sampler" ]] && { wait "$sampler" || true; }
  ready_probe "$1" "$2" "$started" "$3"
}
CYCLES="${KOALA_W09B3_CYCLES:-5}"
echo "$CYCLES" >"$EVIDENCE/cycles.txt"
mkdir -p "$EVIDENCE/cases" "$RUN/src/sub" "$RUN/rootfs/bin" "$RUN/tree/d"
SRC="$(cd "$RUN/src" && pwd -P)"
echo "src-v1" >"$SRC/readme.txt"; echo "nested" >"$SRC/sub/n.txt"
cp "$TOOLS/busybox" "$RUN/rootfs/bin/busybox"; chmod 755 "$RUN/rootfs/bin/busybox"
xattr -c "$RUN/rootfs/bin/busybox"
COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -C "$RUN/rootfs" -cf "$RUN/rootfs.tar" bin
head -c 200000 /dev/urandom >"$RUN/tree/d/blob.bin"; echo "tree" >"$RUN/tree/t.txt"
cli start system start --timeout 120

# 1: create and start a full environment.
kcase volume-create -- volume create dev-data --size 1GiB --wait --timeout 120
kcase create -- create dev --catalog fixture-full --volume dev-data:/data --mount "$SRC:/src:ro" --wait --timeout 300
COLD_STARTED="$(now)"
kcase start -- start dev --wait --timeout 900
since "$COLD_STARTED" >"$EVIDENCE/cases/start.seconds"
ready_probe full-cold dev "$COLD_STARTED" full
K exec dev -- /bin/sh -c 'systemd-analyze blame --no-pager | head -15; echo; systemd-analyze critical-chain docker.service --no-pager' \
  </dev/null >"$EVIDENCE/boot/full-cold.blame" 2>&1 || true
kcase inspect -- inspect --json dev

# 2: systemd.
kcase systemd -- exec dev -- /bin/sh -c 'systemctl is-system-running --wait; systemctl --failed --no-legend --plain | head -20'
kcase units -- exec dev -- /bin/sh -c 'systemctl is-active docker containerd'

# 3: Docker with an image imported from a copied tar, no network.
kcase cp-rootfs -- cp "$RUN/rootfs.tar" dev:/tmp/rootfs.tar
kcase docker-import -- exec dev -- /bin/sh -c 'docker import /tmp/rootfs.tar koala/bb:1 && docker image inspect koala/bb:1 --format "{{.Id}}"'
kcase docker-run -- exec dev -- docker run --rm --network none koala/bb:1 /bin/busybox echo docker-ok
kcase docker-detached -- exec dev -- docker run -d --name ticker --network none koala/bb:1 /bin/busybox sleep 600
kcase docker-ps -- exec dev -- docker ps --filter name=ticker --format '{{.Names}} {{.Status}}'

# 4: everyday use.
kcase exec-write -- exec dev -- /bin/sh -c 'echo dev-42 >/data/state && cat /data/state && cat /src/readme.txt'
kcase exec-ro -- exec dev -- /bin/sh -c 'if echo x >/src/x 2>/dev/null; then echo wrote; exit 9; fi; echo refused'
kcase cp-in -- cp "$RUN/tree" dev:/tmp/tree
kcase cp-back -- cp dev:/tmp/tree "$RUN/tree-back"
diff -r "$RUN/tree" "$RUN/tree-back" >"$EVIDENCE/cases/tree-diff.txt" 2>&1 && echo same >"$EVIDENCE/cases/tree-same" || echo differ >"$EVIDENCE/cases/tree-same"
EXEC_ID="$(sed -n 's/^execution //p' "$EVIDENCE/cases/exec-write.err" | head -1)"
kcase logs-exec -- logs dev --execution "$EXEC_ID"
kcase stats -- stats --json dev
kcase console -- console dev

# 5: a manager SIGKILL with a detached exec in flight.
"$KOALA" --socket "$SOCK" exec dev -- /bin/sh -c 'echo long-started; sleep 15; echo long-done; exit 5' </dev/null \
  >"$EVIDENCE/cases/long.out" 2>"$EVIDENCE/cases/long.err" &
LONG_PID=$!
for _ in $(seq 150); do grep -q long-started "$EVIDENCE/cases/long.out" 2>/dev/null && break; sleep 0.2; done
kill -TERM "$LONG_PID"; set +e; wait "$LONG_PID"; echo $? >"$EVIDENCE/cases/long.exit"; set -e
LONG_EXEC="$(sed -n 's/^execution //p' "$EVIDENCE/cases/long.err" | head -1)"
launchctl kill SIGKILL "$JOB"; sleep 2
cli restart system start --timeout 120
kcase inspect-after -- inspect --json dev
kcase long-attach -- attach --no-stdin "$LONG_EXEC"
kcase docker-ps-after -- exec dev -- docker ps --filter name=ticker --format '{{.Names}} {{.Status}}'
kcase exec-after -- exec dev -- /bin/sh -c 'cat /data/state'
kcase cp-after -- cp dev:/data/state "$RUN/state-after.txt"
cat "$RUN/state-after.txt" >"$EVIDENCE/cases/cp-after.host" 2>/dev/null || true
kcase logs-after -- logs dev --execution "$EXEC_ID"
kcase stats-after -- stats --json dev

# Boot and lifecycle measurements: warm cycles of the full VM (the first also
# restores the Degraded VM to Running), then a lean VM's cold start and cycles.
for i in $(seq "$CYCLES"); do
  boot_cycle "full-$i" dev full $([[ "$i" == 2 ]] && echo sample)
  [[ "$i" == 1 ]] && kcase cycle1-inspect -- inspect --json dev
done
kcase stats-full -- stats --json dev
vm_doc lean '{"internet":false}'
kcase lean-create -- create -f "$RUN/lean.json" --wait --timeout 300
LEAN_STARTED="$(now)"
kcase lean-cold-start -- start lean --wait --timeout 300
since "$LEAN_STARTED" >"$EVIDENCE/cases/lean-cold-start.seconds"
ready_probe lean-cold lean "$LEAN_STARTED" lean
for i in $(seq "$CYCLES"); do boot_cycle "lean-$i" lean lean $([[ "$i" == 2 ]] && echo sample); done
kcase stats-lean -- stats --json lean
kcase lean-stop -- stop lean --wait --timeout 300
kcase lean-rm -- rm lean --wait --timeout 120

# 6: stop and remove.
timed stop -- stop dev --wait --timeout 300
kcase rm -- rm dev --wait --timeout 120
kcase volume-rm -- volume rm dev-data --wait --timeout 120
kcase list-final -- list --json
kcase volumes-final -- volume list --json

cli stop-final system stop --stop-vms --timeout 300
cp -R "$RUN/roots/state" "$EVIDENCE/state" 2>/dev/null || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
python3 "$SCRIPT_DIR/validate_w09b3.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09B3_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
