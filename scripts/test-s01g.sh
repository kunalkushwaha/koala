#!/bin/bash
# S01G: what a VM's connects meet at the network helper's pending-dial limit
# (32), on the launchd production manager with this checkout's build (D07a's
# setup). A browser VM from debian:trixie-slim (pinned by digest) runs
# examples/x-agent/vm/start.sh (Chromium with DevTools on the VM's 127.0.0.1),
# then scripts/s01g/measure.py, in the VM:
#   connects  UDP bursts as QUIC opens them, then 30, 64 and 128 TCP connects at
#             once to 1.1.1.1:443 (S01D's and R02O's check, and the limit's)
#   pages     Chromium loads heavy public pages while the guest's SYN-SENT
#             sockets are sampled every 50 ms
# Run it before and after S01G's change, with LABEL naming the build.
#
#   test-s01g.sh LABEL      KOALA_S01G_IMAGE=REF overrides the image
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
LABEL="${1:?usage: test-s01g.sh LABEL}"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
REPOSITORY=docker.io/library/debian; TAG_NAME=trixie-slim
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$LABEL-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s01g/evidence/$STAMP"
BUILD="${KOALA_S01G_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s01g-$TAG"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN/share"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s01g/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s01g/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VM's network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "evidence: $EVIDENCE"
INSTALLED=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; python3 --version; git -C "$ROOT" rev-parse HEAD
  echo "status:"; git -C "$ROOT" status --short; git -C "$ROOT" diff -- NetworkHelper | shasum -a 256
  go -C "$ROOT/NetworkHelper" list -m gvisor.dev/gvisor github.com/containers/gvisor-tap-vsock; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$LABEL" >"$EVIDENCE/label.txt"
# The tag's digest, from Docker Hub (an anonymous pull token; never printed).
HUB_TOKEN="$(curl -s -m 30 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull' \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
DIGEST="$(curl -sI -m 30 -H "Authorization: Bearer $HUB_TOKEN" -H 'Accept: application/vnd.oci.image.index.v1+json' \
  -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/library/debian/manifests/$TAG_NAME" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
unset HUB_TOKEN
IMAGE="${KOALA_S01G_IMAGE:-$REPOSITORY@$DIGEST}"
echo "$REPOSITORY:$TAG_NAME -> $IMAGE" >"$EVIDENCE/image-reference.txt"


# --- Build: production binaries and the guest tools (as B01A3; no broker in D07a).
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
  --tag koala-s01g-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s01g-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-s01g-$TAG" koala-s01g-guest-builder >/dev/null
docker cp "koala-s01g-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-s01g-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-s01g-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"


# --- The guest's scripts (read-only share).
cp "$ROOT/examples/x-agent/vm/start.sh" "$SCRIPT_DIR/s01g/measure.py" "$RUN/share/"
chmod -R go+rX "$RUN/share"
SHARE="$(cd "$RUN/share" && pwd -P)"

python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
c["networkHelper"] = sys.argv[2]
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
gx() {  # NAME SCRIPT: a shell command in the VM, as root
  set +e; K exec browser -- /bin/bash -c "$2" </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
  echo $? >"$EVIDENCE/guest/$1.exit"; set -e
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
kcase volume-create -- volume create s01g-profile --size 2GiB --wait
kcase create -- create browser --image "$IMAGE" --mode service --memory 4096 --cpus 4 --disk 16384 \
  --volume s01g-profile:/profile --mount "$SHARE:/s01g:ro" --wait --timeout 1800 -- /bin/bash /s01g/start.sh
kcase start -- start browser --wait --timeout 1800
# Chromium's first start installs the packages (minutes); wait for its "ready".
for _ in $(seq 240); do
  [[ "$(K exec browser -- /bin/sh -c 'grep -c ", ready$" /profile/start.log 2>/dev/null' </dev/null 2>/dev/null)" -ge 1 ]] && break
  K inspect browser --json </dev/null 2>/dev/null | grep -q '"observedState" *: *"\(Stopped\|Failed\)"' && break
  sleep 5
done
gx start-log 'cat /profile/start.log'
gx connects 'python3 /s01g/measure.py connects'
gx pages 'cd /tmp && python3 /s01g/measure.py pages'
gx netstat-after 'awk "NR>1 {print \$4}" /proc/net/tcp /proc/net/tcp6 | sort | uniq -c'

kcase stop -- stop browser --wait --timeout 300
kcase rm -- rm browser --wait --timeout 300
kcase volume-rm -- volume rm s01g-profile
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
for _ in $(seq 0 20); do pgrep -f -- "--run-dir $RUN/rt/" >/dev/null || break; sleep 0.5; done
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
date +%s >"$EVIDENCE/ended-epoch.txt"
pmset -g log 2>/dev/null | grep -E '^[0-9-]+ [0-9:]+ [+-][0-9]{4} (Sleep|DarkWake|Wake) ' >"$EVIDENCE/pmset-sleep.txt" || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_s01g.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
