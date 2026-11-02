#!/bin/bash
# C21 (#285) and C23 (#290) on macOS, with a full (systemd) VM from the F08
# catalog image `fixture-full`. A development manager is run directly (the
# user's own manager and ~/.koala/run are untouched):
#   1. C23: ROUNDS rounds of files written in the guest without a sync, then
#      at once `koala stop` and `koala start`: each file comes back whole; the
#      guest doesn't take itself for a container (no /.dockerenv);
#   2. C21: a failing unit of the guest's own: the VM still starts, Running;
#   3. C21: koala-network.service made to fail: the start fails BOOT_FAILED
#      and `koala inspect` names the unit.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#   scripts/test-c21-c23-mac.sh [ROUNDS]   (default 3)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
ROUNDS="${1:-3}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c21c23mac/evidence/$STAMP"
BUILD="${KOALA_C21C23MAC_BUILD:-$ROOT/.artifacts/c21c23mac/build}"
RUN="/private/tmp/koala-c21c23mac-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c21c23mac/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c21c23mac/swiftpm-module-cache"
REGISTRY_PID=""; MANAGER_PID=""
cleanup() {
  [[ -n "$MANAGER_PID" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -9 -f -- "${RUN#/private}/rt/" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-before.txt" || true

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/c21c23mac/go-cache" GOMODCACHE="$ROOT/.artifacts/c21c23mac/go-mod" \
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
# The guest's exec-status helper, built as W08B2 does.
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-c21c23mac-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-c21c23mac-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-c21c23mac-${TOKEN:0:8}" koala-c21c23mac-guest-builder >/dev/null
docker cp "koala-c21c23mac-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-c21c23mac-${TOKEN:0:8}" >/dev/null

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
# The local registry (tools/busybox), as W17.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]; c["networkHelper"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

manager() {  # BINARY NET EXTRACTOR LOG: (re)start the manager on the same state
  [[ -n "$MANAGER_PID" ]] && { kill "$MANAGER_PID" >/dev/null 2>&1; wait "$MANAGER_PID" 2>/dev/null; } || true
  python3 - "$RUN/manager.json" "$2" "$3" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["networkHelper"] = sys.argv[2]; c["imageExtractor"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
  "$1" --config "$RUN/manager.json" >>"$EVIDENCE/$4" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && break; sleep 0.5; done
}
cli() {  # NAME ARGS...: the real CLI, with a private home, stdin not a terminal
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" </dev/null \
    >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
tmo() { perl -e 'alarm shift; exec @ARGV' "$@"; }  # SECONDS COMMAND...: macOS has no timeout(1)
K() { HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@"; }
IMAGE="$REGISTRY/tools/busybox:v1"
vmstate() { K inspect "$1" --json 2>/dev/null | python3 -c 'import json,sys; b=json.load(sys.stdin); b=b.get("vm", b); print(b.get("observedState") or "")' 2>/dev/null; }

gx() {  # NAME SCRIPT: a root shell in the full VM's own root, through systemd-run
  cli "$1" exec full -- systemd-run --wait --pipe --quiet /bin/sh -c "$2"
}

manager "$MANAGER" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$APP/Contents/MacOS/koala-image-extractor" manager.log
cli sysinfo-before system info --json
cli create create full --catalog fixture-full --mode environment --wait --timeout 300
cli sysinfo-after system info --json
cli start start full --wait --timeout 900

# 1. C23: writes the guest hadn't synced survive `koala stop`.
for n in $(seq "$ROUNDS"); do
  gx "write-$n" "echo round-$n >/etc/c23-r$n; head -c 4194304 /dev/zero | tr '\\0' x >/var/c23-r$n"
  cli "stop-$n" stop full --wait --timeout 300
  cli "start-$n" start full --wait --timeout 900
  gx "read-$n" "printf 'etc=%s\\n' \"\$(cat /etc/c23-r$n 2>/dev/null || echo missing)\"; printf 'var_bytes=%s var_x=%s\\n' \"\$(wc -c </var/c23-r$n 2>/dev/null || echo 0)\" \"\$(tr -d x </var/c23-r$n 2>/dev/null | wc -c)\""
  [ "$n" = 1 ] && gx container "printf 'detect_virt_c=%s\\n' \"\$(systemd-detect-virt -c)\"; if [ -e /.dockerenv ]; then echo dockerenv=present; else echo dockerenv=absent; fi"
done

# 2. C21: a failing unit of the guest's own; the VM still starts.
gx unit "printf '[Unit]\\nDescription=C21 failing unit\\n[Service]\\nType=oneshot\\nExecStart=/bin/false\\n[Install]\\nWantedBy=multi-user.target\\n' >/etc/systemd/system/c21-fail.service && systemctl enable c21-fail.service && sync"
cli stop-unit stop full --wait --timeout 300
cli start-unit start full --wait --timeout 900
cli state-unit inspect full --json
gx unit-status "systemctl is-failed c21-fail.service; systemctl is-system-running"

# 3. C21: koala-network.service fails at boot; the start fails and says why.
gx dropin "mkdir -p /etc/systemd/system/koala-network.service.d && printf '[Service]\\nExecStartPre=/bin/false\\n' >/etc/systemd/system/koala-network.service.d/c21.conf && systemctl daemon-reload && sync"
cli stop-net stop full --wait --timeout 300
cli start-net start full --wait --timeout 900
cli inspect-net inspect full
cli state-net inspect full --json

cli stop-end stop full --wait --timeout 300
cli rm rm full
kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "${RUN#/private}/rt/" >"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_c21_c23_mac.py" "$EVIDENCE" "$ROUNDS" | tee "$EVIDENCE/validate.txt"
