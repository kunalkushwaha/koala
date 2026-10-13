#!/bin/bash
# W10B: a failed start says why. On the launchd production manager, lean
# service VMs from the local registry: `ghostuser` (process.user "ghost",
# absent from the image's /etc/passwd), `nocommand` (a program that does not
# exist: the guest's errno 2) and `ok` (the control). `koala start --wait`
# must print the reason after EXEC_START_FAILED, `koala inspect` must show
# lastFailure, and `exec --user ghost` must name the user. The serial log of
# a failed run is recorded (W10E's validate_w10e.py checks it).
#
#   test-w10b.sh          KOALA_W10B_FAST=1 skips the trailing swift test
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
EVIDENCE="$ROOT/.artifacts/w10b/evidence/$STAMP"
BUILD="${KOALA_W10B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w10b-$TAG"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w10b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w10b/swiftpm-module-cache"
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
  --tag koala-w10b-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w10b-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-w10b-$TAG" koala-w10b-guest-builder >/dev/null
docker cp "koala-w10b-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w10b-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w10b-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("w10b-unused-" + secrets.token_hex(8))' "$RUN/registry-password"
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
gx() {  # NAME VM [EXEC OPTIONS...] (runs $ID; no retry since W10B)
  local name="$1" vm="$2"; shift 2
  set +e; K exec "$@" "$vm" -- /bin/sh -c "$ID" </dev/null >"$EVIDENCE/guest/$name.out" 2>"$EVIDENCE/guest/$name.err"
  echo $? >"$EVIDENCE/guest/$name.exit"; set -e
}
kstop() {  # NAME VM (no retry: W10B fixed the CONFLICT race)
  kcase "$1" -- stop "$2" --wait --timeout 300
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1

python3 - "$RUN" "$REGISTRY" <<'PY'
import json, sys
run, registry = sys.argv[1:3]
def doc(name, process):
    return {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
        "name": name, "mode": "service", "profile": "lean",
        "image": {"kind": "oci", "reference": f"{registry}/tools/busybox:v1", "platform": "linux/arm64"},
        "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024}, "process": process,
        "network": {"internet": False, "allow": [], "publish": []},
        "shares": [], "volumes": [], "secrets": []}}
sleep = ["/bin/sh", "-c", "exec busybox sleep 100000"]
json.dump(doc("ghostuser", {"user": "ghost", "arguments": sleep}), open(f"{run}/ghostuser.json", "w"), indent=2)
json.dump(doc("nocommand", {"arguments": ["/no/such/program"]}), open(f"{run}/nocommand.json", "w"), indent=2)
json.dump(doc("ok", {"arguments": sleep}), open(f"{run}/ok.json", "w"), indent=2)
PY
for vm in ghostuser nocommand ok; do
  cp "$RUN/$vm.json" "$EVIDENCE/cases/"
  kcase "create-$vm" -- create -f "$RUN/$vm.json" --wait --timeout 120
  kcase "start-$vm" -- start "$vm" --wait --timeout 300
done
sleep 3   # a later start failure is found by the primary monitor
for vm in ghostuser nocommand ok; do kcase "inspect-$vm" -- inspect --json "$vm"; done
kcase exec-ghost -- exec --user ghost ok -- /bin/sh -c 'echo should-not-run'
kcase exec-ok -- exec ok -- /bin/sh -c 'echo ran'
# The serial log of the failed run (the RETENTION_EXPIRED finding).
for vm in ghostuser nocommand; do
  kcase "events-$vm" -- events --vm "$vm" --json
  run_id="$(python3 - "$EVIDENCE/cases/events-$vm.out" <<'PY'
import json, sys
ids = []
for line in open(sys.argv[1]):
    line = line.strip()
    if not line:
        continue
    try:
        value = json.loads(line)
    except ValueError:
        continue
    for event in (value if isinstance(value, list) else value.get("items", [value])):
        if isinstance(event, dict) and event.get("runId"):
            ids.append(event["runId"])
print(ids[-1] if ids else "")
PY
)"
  echo "$run_id" >"$EVIDENCE/cases/run-id-$vm.txt"
  kcase "console-$vm" -- console "$vm"
  [[ -n "$run_id" ]] && kcase "logs-serial-$vm" -- logs "$vm" --serial --run "$run_id"
done
kcase stop-ok -- stop ok --wait --timeout 300
for vm in ghostuser nocommand ok; do kcase "rm-$vm" -- rm "$vm" --wait --timeout 120; done
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/toolchain.txt" \( -name 'koala*' -o -name 'Koala*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_w10b.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
if [[ -z "${KOALA_W10B_FAST:-}" ]]; then
  swift test --disable-sandbox --disable-automatic-resolution --no-parallel --scratch-path "$BUILD" 2>&1 \
    | tee "$EVIDENCE/full-swift-test.txt" | tail -3
fi
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
