#!/bin/bash
# W10A: named image users and HOME on real lean VMs, through the launchd
# production manager and the App-Sandboxed image extractor. Images from the
# local registry fixture: `tools/rootuser` (User root, as Hermes's image),
# `tools/users` (two layers; User app, 1000:1000, /home/app, group staff 50)
# and `tools/busybox` (no user, the control). Each service VM's primary
# process records its uid, gid and HOME; `koala exec` checks every selector
# form, an explicit HOME, unknown names, and the prepared-image key records.
#
#   test-w10a.sh          KOALA_W10A_FAST=1 skips the trailing swift test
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
EVIDENCE="$ROOT/.artifacts/w10a/evidence/$STAMP"
BUILD="${KOALA_W10A_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w10a-$TAG"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w10a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w10a/swiftpm-module-cache"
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
  --tag koala-w10a-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w10a-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-w10a-$TAG" koala-w10a-guest-builder >/dev/null
docker cp "koala-w10a-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w10a-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w10a-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("w10a-unused-" + secrets.token_hex(8))' "$RUN/registry-password"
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
gx() {  # NAME VM [EXEC OPTIONS...] (runs $ID; retries a W10D 409)
  local name="$1" vm="$2"; shift 2
  for _ in $(seq 20); do
    set +e; K exec "$@" "$vm" -- /bin/sh -c "$ID" </dev/null >"$EVIDENCE/guest/$name.out" 2>"$EVIDENCE/guest/$name.err"
    echo $? >"$EVIDENCE/guest/$name.exit"; set -e
    grep -q "409 CONFLICT" "$EVIDENCE/guest/$name.err" || break
    echo conflict >>"$EVIDENCE/guest/$name.conflicts"; sleep 0.5
  done
}
# W10D: a stop can collide with the primary monitor's 250 ms poll and fail
# with CONFLICT at once. Until W10D, retry it (each attempt is recorded).
kstop() {  # NAME VM
  for attempt in $(seq 10); do
    kcase "$1" -- stop "$2" --wait --timeout 300
    grep -q CONFLICT "$EVIDENCE/cases/$1.out" "$EVIDENCE/cases/$1.err" 2>/dev/null || break
    echo "attempt $attempt: CONFLICT" >>"$EVIDENCE/cases/$1.conflicts"; sleep 0.5
  done
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1

# Service VMs: the primary records its identity in /tmp/primary, then sleeps.
python3 - "$RUN" "$REGISTRY" <<'PY'
import json, sys
run, registry = sys.argv[1:3]
primary = ["/bin/sh", "-c", 'echo uid=$(busybox id -u) gid=$(busybox id -g) HOME=${HOME:-unset} >/tmp/primary; exec busybox sleep 100000']
for name, repo in (("rootvm", "tools/rootuser"), ("usersvm", "tools/users"), ("plainvm", "tools/busybox")):
    json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
        "name": name, "mode": "service", "profile": "lean",
        "image": {"kind": "oci", "reference": f"{registry}/{repo}:v1", "platform": "linux/arm64"},
        "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
        "process": {"arguments": primary},
        "network": {"internet": False, "allow": [], "publish": []},
        "shares": [], "volumes": [], "secrets": []}}, open(f"{run}/{name}.json", "w"), indent=2)
PY
for vm in rootvm usersvm plainvm; do
  cp "$RUN/$vm.json" "$EVIDENCE/cases/"
  kcase "create-$vm" -- create -f "$RUN/$vm.json" --wait --timeout 120
  kcase "start-$vm" -- start "$vm" --wait --timeout 300
done
primary() {  # NAME VM: read the primary's record as root (retries a W10D 409)
  for _ in $(seq 20); do
    set +e; K exec --user 0 "$2" -- /bin/sh -c 'cat /tmp/primary' </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
    echo $? >"$EVIDENCE/guest/$1.exit"; set -e
    grep -q "409 CONFLICT" "$EVIDENCE/guest/$1.err" || break
    echo conflict >>"$EVIDENCE/guest/$1.conflicts"; sleep 0.5
  done
}
sleep 2
primary primary-rootvm rootvm
primary primary-usersvm usersvm
primary primary-plainvm plainvm

gx root-default rootvm
gx users-default usersvm
gx users-app-staff usersvm --user app:staff
gx users-app-app usersvm --user app:app
gx users-uid usersvm --user 1000
gx users-uid-group usersvm --user 1000:staff
gx users-root usersvm --user root
gx users-home usersvm --env HOME=/x
gx users-ghost usersvm --user ghost
gx users-ghost-group usersvm --user app:ghost
gx plain-default plainvm
gx plain-numeric plainvm --user 42:43

# The prepared-image key records: the new builder, with the image's users.
find "$RUN/roots" -path '*/prepared/keys/*.json' -type f -print0 | xargs -0 cat >"$EVIDENCE/key-records.jsonl" 2>/dev/null || true
find "$RUN/roots" -path '*/prepared/keys/*.json' -type f | wc -l | tr -d ' ' >"$EVIDENCE/key-count-1.txt"
# A restart reuses the prepared image (no second build) and keeps the user.
kcase inspect-usersvm-1 -- inspect --json usersvm
kstop stop-usersvm usersvm
kcase start-usersvm-2 -- start usersvm --wait --timeout 300
kcase inspect-usersvm-2 -- inspect --json usersvm
sleep 2
primary primary-usersvm-2 usersvm
find "$RUN/roots" -path '*/prepared/keys/*.json' -type f | wc -l | tr -d ' ' >"$EVIDENCE/key-count-2.txt"

for vm in rootvm usersvm plainvm; do kstop "stop-$vm-final" "$vm"; kcase "rm-$vm" -- rm "$vm" --wait --timeout 120; done
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/toolchain.txt" \( -name 'koala*' -o -name 'Koala*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_w10a.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
if [[ -z "${KOALA_W10A_FAST:-}" ]]; then
  swift test --disable-sandbox --disable-automatic-resolution --no-parallel --scratch-path "$BUILD" 2>&1 \
    | tee "$EVIDENCE/full-swift-test.txt" | tail -3
fi
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
