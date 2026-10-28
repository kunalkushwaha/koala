#!/bin/bash
# W18: `koala system info` on a real development manager, run directly (the
# user's installed manager keeps dev.koala.manager) from an install-shaped
# path (versions/0.0.0-test/), so its version is read as installed managers'
# are: capacity for new VMs as VMs start, a refusal for memory, the audit
# copy. Disk refusals are unit-tested only: this Mac's disk is never filled.
# The validator prints one PASS/FAIL line per check and a RESULT line.
#   scripts/test-w18.sh          the run, then the full swift test
#   KOALA_W18_FAST=1 ...         the run only (iteration)
# The release build shares W18's scratch directory (KOALA_W18_BUILD), so a
# second ~9 GB build tree isn't made.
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
EVIDENCE="$ROOT/.artifacts/w18/evidence/$STAMP"
BUILD="${KOALA_W18_BUILD:-$ROOT/.artifacts/w17/build}"
RUN="/tmp/koala-w18-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/config" "$EVIDENCE/probes" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w18/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w18/swiftpm-module-cache"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/w18/go-cache" GOMODCACHE="$ROOT/.artifacts/w18/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/versions/0.0.0-test/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
mkdir -p "$RUN/versions/0.0.0-test"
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
# The guest's exec-status helper: a prebuilt one (KOALA_W18_HELPER, e.g. a
# validated runtime's guest-tools/koala-exec-status), else built as W08B2 does.
if [[ -n "${KOALA_W18_HELPER:-}" ]]; then
  cp "$KOALA_W18_HELPER" "$RUN/helper"
  shasum -a 256 "$KOALA_W18_HELPER" >"$EVIDENCE/guest-helper.txt"
else
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # R01A
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag koala-w18-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
  docker rm -f "koala-w18-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-w18-${TOKEN:0:8}" koala-w18-guest-builder >/dev/null
  docker cp "koala-w18-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
  docker rm -f "koala-w18-${TOKEN:0:8}" >/dev/null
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

info() {  # NAME: system info, text and JSON
  cli "$1" system info
  cli "$1-json" --json system info
}

configure base '{}'
start_manager base
vm_doc s1 '{"internet":false}'
vm_doc s2 '{"internet":false}'
for vm in s1 s2; do cli "create-$vm" create -f "$RUN/$vm.json" --wait; done
info info-idle
cli start-s1 start s1 --wait --timeout 300
info info-one
cli start-s2 start s2 --wait --timeout 300
info info-two

# AC2: a VM asking for more memory than is free for new VMs is refused.
BIG_MIB="$(python3 -c 'import json,sys; m=json.load(open(sys.argv[1]))["status"]["admission"]["memory"]; print(min(131072, m["availableBytes"] // 1048576 + 512))' "$EVIDENCE/cli/info-two-json.out")"
echo "$BIG_MIB" >"$EVIDENCE/big-mib.txt"
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"big","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":%s,"diskMiB":1024},"network":{"internet":false}}}' \
  "$REGISTRY" "$BIG_MIB" >"$RUN/big.json"
cli create-big create -f "$RUN/big.json" --wait
cli start-big start big --wait --timeout 120
info info-refused
api status-raw /v1/system/status
api system-raw /v1/system

# AC4: the audit copy catches up (VM events above were copied).
sleep 3
info info-copied

cli stop-s1 stop s1 --wait --timeout 300
cli stop-s2 stop s2 --wait --timeout 300
info info-stopped

# --- end of phases ----------------------------------------------------------
stop_manager
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-after.txt" || true
cp "$RUN/manager-base.json" "$EVIDENCE/config/base.json"

python3 "$SCRIPT_DIR/validate_w18.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"; [[ -n "${KOALA_W18_FAST:-}" ]] && exit 0
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w18.sh"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
