#!/bin/bash
# W10D: the primary monitor's poll no longer refuses exec or stop. On the
# launchd production manager, one lean service VM (its primary sleeps, so the
# monitor polls every 250 ms) takes 200 sequential execs, 100 more from four
# concurrent loops, and 10 stop/start cycles, none retried. Any CONFLICT or
# 409 fails the run. (The control, on the unfixed manager: W10D's runs 1-2.)
#
#   test-w10d.sh          KOALA_W10D_FAST=1 skips the trailing swift test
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
EVIDENCE="$ROOT/.artifacts/w10d/evidence/$STAMP"
BUILD="${KOALA_W10D_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w10d-$TAG"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w10d/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w10d/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "evidence: $EVIDENCE"
INSTALLED=""; REGISTRY_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

# --- Build: production binaries, the sandboxed extractor, guest tools (as B01A2b).
for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor; do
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
  --tag koala-w10d-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w10d-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-w10d-$TAG" koala-w10d-guest-builder >/dev/null
docker cp "koala-w10d-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w10d-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w10d-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("w10d-unused-" + secrets.token_hex(8))' "$RUN/registry-password"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$RUN/registry-audit.jsonl" \
  --password-file "$RUN/registry-password" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"

python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]; c["networkHelper"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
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
gx() {  # NAME VM [EXEC OPTIONS...] (runs $ID; no retry since W10D)
  local name="$1" vm="$2"; shift 2
  set +e; K exec "$@" "$vm" -- /bin/sh -c "$ID" </dev/null >"$EVIDENCE/guest/$name.out" 2>"$EVIDENCE/guest/$name.err"
  echo $? >"$EVIDENCE/guest/$name.exit"; set -e
}
kstop() {  # NAME VM (no retry: W10D fixed the CONFLICT race)
  kcase "$1" -- stop "$2" --wait --timeout 300
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1

python3 - "$RUN" "$REGISTRY" <<'PY'
import json, sys
run, registry = sys.argv[1:3]
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": "svc", "mode": "service", "profile": "lean",
    "image": {"kind": "oci", "reference": f"{registry}/tools/busybox:v1", "platform": "linux/arm64"},
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", "exec busybox sleep 100000"]},
    "network": {"internet": False, "allow": [], "publish": []},
    "shares": [], "volumes": [], "secrets": []}}, open(f"{run}/svc.json", "w"), indent=2)
PY
cp "$RUN/svc.json" "$EVIDENCE/cases/"
kcase create-svc -- create -f "$RUN/svc.json" --wait --timeout 120
kcase start-svc -- start svc --wait --timeout 300
mkdir -p "$EVIDENCE/stress"
xloop() {  # LABEL COUNT: sequential execs, each recorded as "exit" and any CONFLICT text
  local label="$1" count="$2" i
  for i in $(seq "$count"); do
    set +e; out="$(K exec svc -- /bin/sh -c 'echo ok' </dev/null 2>&1)"; code=$?; set -e
    echo "$code $(printf '%s' "$out" | tr '\n' ' ' | head -c 200)" >>"$EVIDENCE/stress/$label.txt"
  done
}
date +%s >"$EVIDENCE/stress/started.txt"
xloop sequential 200
LOOPS=()
for n in 1 2 3 4; do xloop "concurrent-$n" 25 & LOOPS+=($!); done
wait "${LOOPS[@]}"   # only the loops: a bare `wait` would also wait for the registry
for cycle in $(seq 10); do
  kcase "stop-$cycle" -- stop svc --wait --timeout 300
  kcase "start-$cycle" -- start svc --wait --timeout 300
  kcase "inspect-$cycle" -- inspect --json svc
  xloop "after-start-$cycle" 3
done
date +%s >"$EVIDENCE/stress/ended.txt"
kcase stop-final -- stop svc --wait --timeout 300
kcase rm-svc -- rm svc --wait --timeout 120
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/toolchain.txt" \( -name 'koala*' -o -name 'Koala*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_w10d.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
if [[ -z "${KOALA_W10D_FAST:-}" ]]; then
  swift test --disable-sandbox --disable-automatic-resolution --no-parallel --scratch-path "$BUILD" 2>&1 \
    | tee "$EVIDENCE/full-swift-test.txt" | tail -3
fi
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
