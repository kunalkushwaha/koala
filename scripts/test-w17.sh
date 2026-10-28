#!/bin/bash
# W17: `koala stats` on a real development manager, run directly (the user's
# installed manager keeps dev.koala.manager): host figures (W17A), guest
# figures through the worker (W17B) and koala-net's byte counters (W17C), on
# lean busybox guests. The validator prints one PASS/FAIL line per check and
# a RESULT line.
#   scripts/test-w17.sh          the run, then the full swift test
#   KOALA_W17_FAST=1 ...         the run only (iteration)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
F08_TOOL="${KOALA_F08_TOOL:-$ROOT/.artifacts/f08/bin/koala-f08}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w17/evidence/$STAMP"
BUILD="${KOALA_W17_BUILD:-$ROOT/.artifacts/w17/build}"
RUN="/tmp/koala-w17-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/config" "$EVIDENCE/probes" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w17/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w17/swiftpm-module-cache"
REGISTRY_PID=""; MANAGER_PID=""
cleanup() {
  [[ -n "$MANAGER_PID" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -9 -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
# Leaked workers from other runs hold RAM and fail admission.
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-before.txt" || true

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/w17/go-cache" GOMODCACHE="$ROOT/.artifacts/w17/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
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
# The guest's exec-status helper: a prebuilt one (KOALA_W17_HELPER, e.g. a
# validated runtime's guest-tools/koala-exec-status), else built as W08B2 does.
if [[ -n "${KOALA_W17_HELPER:-}" ]]; then
  cp "$KOALA_W17_HELPER" "$RUN/helper"
  shasum -a 256 "$KOALA_W17_HELPER" >"$EVIDENCE/guest-helper.txt"
else
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # R01A
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag koala-w17-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
  docker rm -f "koala-w17-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-w17-${TOKEN:0:8}" koala-w17-guest-builder >/dev/null
  docker cp "koala-w17-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
  docker rm -f "koala-w17-${TOKEN:0:8}" >/dev/null
fi
# Lean guests only: check the F08 runtime rather than rebuild it.
"$F08_TOOL" validate --artifact-dir "$F08" >"$EVIDENCE/f08-validate.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
# The base configuration: pinned registry and the network helper.
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
path, pin, helper = sys.argv[1:4]
config = json.load(open(path)); config["registryLeafSHA256"] = pin; config["networkHelper"] = helper
json.dump(config, open(path, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$RUN/manager-base.json"

# configure NAME JSON-PATCH: manager.json = the base with top-level keys set
# (a null value removes the key); kept in config/NAME.json.
configure() {
  python3 - "$RUN/manager-base.json" "$RUN/manager.json" "$2" <<'PY'
import json, sys
base, out, patch = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
config = json.load(open(base))
for key, value in patch.items():
    if value is None: config.pop(key, None)
    else: config[key] = value
json.dump(config, open(out, "w"), indent=2, sort_keys=True)
PY
  cp "$RUN/manager.json" "$EVIDENCE/config/$1.json"
}
start_manager() {  # NAME: start, wait for the socket; the log goes to manager-NAME.log
  "$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager-$1.log" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && return 0; sleep 0.5; done
  echo "manager not ready" >&2; return 1
}
stop_manager() {
  [[ -n "$MANAGER_PID" ]] || return 0
  kill -TERM "$MANAGER_PID" 2>/dev/null || true; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
  rm -f "$SOCK"
}
refused_start() {  # NAME: a configuration the manager must refuse
  set +e
  "$MANAGER" --config "$RUN/manager.json" >"$EVIDENCE/refused-$1.log" 2>&1 &
  local pid=$!
  for _ in $(seq 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid"; echo "still-running" >"$EVIDENCE/refused-$1.exit"
  else wait "$pid"; echo $? >"$EVIDENCE/refused-$1.exit"; fi
  [[ -S "$SOCK" ]] && echo yes >"$EVIDENCE/refused-$1.socket" || echo no >"$EVIDENCE/refused-$1.socket"
  set -e
}
cli() {  # NAME ARGS...: the real CLI, with a private home
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" \
    >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
snapshot() {  # NAME: a consistent copy of the state database
  sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/$1.sqlite3'"
  sqlite3 "$EVIDENCE/$1.sqlite3" 'PRAGMA journal_mode=DELETE;' >/dev/null
}
vm_doc() {  # NAME NETWORK_JSON
  printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"%s","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},"network":%s}}' \
    "$1" "$REGISTRY" "$2" >"$RUN/$1.json"
}
api() {  # NAME PATH: the raw API answer
  curl -s --unix-socket "$SOCK" "http://koala$2" >"$EVIDENCE/api/$1.json"
}
interrupted() {  # NAME SECONDS ARGS...: the CLI until SIGINT after SECONDS
  local name="$1" seconds="$2"; shift 2
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" \
    >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err" &
  local pid=$!
  sleep "$seconds"; kill -INT "$pid" 2>/dev/null || true
  set +e; wait "$pid"; echo $? >"$EVIDENCE/cli/$name.exit"; set -e
}

configure base '{}'
start_manager base
P_WEB=$((20000 + RANDOM % 20000)); echo "$P_WEB" >"$EVIDENCE/web-port.txt"
vm_doc s1 "{\"internet\":false,\"allow\":[],\"publish\":[{\"protocol\":\"tcp\",\"hostAddress\":\"127.0.0.1\",\"hostPort\":$P_WEB,\"guestPort\":8080}]}"
vm_doc s2 '{"internet":false}'
vm_doc s3 '{"internet":false}'
for vm in s1 s2 s3; do cli "create-$vm" create -f "$RUN/$vm.json" --wait; done

# --- Nothing running yet; s3 stays stopped throughout ------------------------
cli table-none stats
cli s3-stopped-json --json stats s3
cli s3-stopped stats s3

# --- W17A: two running VMs ---------------------------------------------------
cli start-s1 start s1 --wait --timeout 300
cli start-s2 start s2 --wait --timeout 300
cli s1-idle-json --json stats s1
api all-idle /v1/stats
cli table-idle stats
cli s1-idle stats s1

# --- W17B: guest memory and CPU ----------------------------------------------
# 200 MiB held by a process (dd's one block, blocked on a pipe nobody reads;
# the guest's /dev/shm is only 64 MiB), then a busy loop for 15 s on its vCPU.
HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec s1 -- /bin/sh -c \
  'dd if=/dev/zero bs=209715200 count=1 2>/dev/null | sleep 10' \
  >"$EVIDENCE/cli/hog-memory.out" 2>"$EVIDENCE/cli/hog-memory.err" &
HOG_PID=$!
sleep 5
cli s1-hogged-json --json stats s1
set +e; wait "$HOG_PID"; echo $? >"$EVIDENCE/cli/hog-memory.exit"; set -e
# AC2 (A): 200 MiB written to the writable disk, synced.
cli fill-disk exec s1 -- /bin/sh -c 'dd if=/dev/zero of=/fill bs=1048576 count=200 2>&1; sync; ls -l /fill'
sleep 1
cli s1-filled-json --json stats s1

HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec s1 -- /bin/sh -c \
  'end=$(($(date +%s) + 15)); while [ "$(date +%s)" -lt "$end" ]; do :; done' \
  >"$EVIDENCE/cli/busy.out" 2>"$EVIDENCE/cli/busy.err" &
BUSY_PID=$!
sleep 3
cli s1-busy-a-json --json stats s1
sleep 2
cli s1-busy-b-json --json stats s1
cli table-busy stats
cli s1-busy stats s1
set +e; wait "$BUSY_PID"; echo $? >"$EVIDENCE/cli/busy.exit"; set -e

# --- W17C: bytes through a published port ------------------------------------
cli web-content exec s1 -- /bin/sh -c 'mkdir -p /root/www && dd if=/dev/zero of=/root/www/big bs=1048576 count=20 2>&1'
HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec s1 -- \
  /bin/busybox httpd -f -p 8080 -h /root/www >"$EVIDENCE/cli/httpd.out" 2>"$EVIDENCE/cli/httpd.err" &
HTTPD_PID=$!
sleep 2
curl -s -o /dev/null -w '%{http_code} %{size_download}\n' "http://127.0.0.1:$P_WEB/big" >"$EVIDENCE/probes/download.txt" || true
sleep 7   # koala-net reports changed counters every 5 s
cli s1-net-json --json stats s1
cli table-net stats
cli s1-net stats s1
kill -INT "$HTTPD_PID" 2>/dev/null || true; set +e; wait "$HTTPD_PID"; echo $? >"$EVIDENCE/cli/httpd.exit"; set -e

# --- AC4 (A): --follow, text and JSON ----------------------------------------
interrupted follow 5 stats --follow
interrupted follow-json 5 --json stats --follow
interrupted follow-s2 5 stats s2 --follow

# --- After a manager restart the figures keep coming --------------------------
stop_manager
start_manager restart
sleep 12   # the network sessions are rebuilt within about 10 s
cli s2-restart-json --json stats s2
cli s1-restart-json --json stats s1

# --- Stopping: the stopped VM leaves the table -------------------------------
cli stop-s1 stop s1 --wait --timeout 300
cli s1-stopped-json --json stats s1
cli s1-stopped stats s1
cli table-one stats
cli stop-s2 stop s2 --wait --timeout 300
cli table-after stats
cli table-after-json --json stats

# --- end of phases ----------------------------------------------------------
stop_manager
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-after.txt" || true
cp "$RUN/manager-base.json" "$EVIDENCE/config/base.json"
HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" stats --help >"$EVIDENCE/cli/help.out" 2>&1 || true

python3 "$SCRIPT_DIR/validate_w17.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"; [[ -n "${KOALA_W17_FAST:-}" ]] && exit 0
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
(cd "$ROOT/NetworkHelper" && GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/w17/go-cache" \
  GOMODCACHE="$ROOT/.artifacts/w17/go-mod" go test ./... && go vet ./...) >"$EVIDENCE/go-test.txt" 2>&1 \
  && echo "go: passed" || echo "go: FAILED"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w17.sh"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
