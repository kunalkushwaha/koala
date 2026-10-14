#!/bin/bash
# D07a: a browser VM, on the launchd production manager (B01A3's setup, with
# this checkout's build). A lean service VM from debian:trixie-slim (pinned by
# digest) runs scripts/d07a/start.sh: Debian's Chromium, Xvfb, x11vnc with a
# password, noVNC on a published port, and Chromium (headed) with its profile
# on a named volume and DevTools on the VM's 127.0.0.1 only. Then, through a
# host-service grant to a stand-in site on the Mac (d07a_site.py):
#   phase 1  the probe attaches over DevTools, reads, signs in, opens a public
#            site and leaves a magenta banner; the screen is captured (xwd) and
#            the live view is checked from the Mac (d07a_liveview.py);
#   phase 2  after stop and start: still signed in, packages not reinstalled;
#   phase 3  after rm and create with the same volume: still signed in.
# No credentials are involved.
#
#   test-d07a.sh      KOALA_D07A_IMAGE=REF overrides the image (default: the tag's digest)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
REPOSITORY=docker.io/library/debian; TAG_NAME=trixie-slim
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/d07a/evidence/$STAMP"
BUILD="${KOALA_D07A_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-d07a-$TAG"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN/share"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/d07a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/d07a/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VM's network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "evidence: $EVIDENCE"
INSTALLED=""; SITE_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  [[ -n "$SITE_PID" ]] && kill "$SITE_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
# On INT or TERM: clean up, then exit. (A trap that only cleans up lets the
# script carry on, and a later cleanup would remove a restored user manager.)
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; python3 --version; git -C "$ROOT" rev-parse HEAD
  echo "status:"; git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$TAG" >"$EVIDENCE/tag.txt"
# The tag's digest, from Docker Hub (an anonymous pull token; never printed).
HUB_TOKEN="$(curl -s -m 30 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull' \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
DIGEST="$(curl -sI -m 30 -H "Authorization: Bearer $HUB_TOKEN" -H 'Accept: application/vnd.oci.image.index.v1+json' \
  -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/library/debian/manifests/$TAG_NAME" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
unset HUB_TOKEN
IMAGE="${KOALA_D07A_IMAGE:-$REPOSITORY@$DIGEST}"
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
  --tag koala-d07a-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-d07a-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-d07a-$TAG" koala-d07a-guest-builder >/dev/null
docker cp "koala-d07a-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-d07a-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-d07a-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

# --- The guest's scripts (read-only share) and the stand-in site on the Mac.
cp "$SCRIPT_DIR/d07a/start.sh" "$SCRIPT_DIR/d07a/probe.py" "$RUN/share/"
chmod -R go+rX "$RUN/share"
SHARE="$(cd "$RUN/share" && pwd -P)"
python3 "$SCRIPT_DIR/d07a_site.py" "$RUN/site.port" "$EVIDENCE/site-capture.jsonl" "$TAG" >"$EVIDENCE/site.log" 2>&1 &
SITE_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/site.port" ]] && break; sleep 0.1; done
SITE_PORT="$(cat "$RUN/site.port")"; SITE="http://host-1.koala.internal:$SITE_PORT"
VIEW_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
echo "$VIEW_PORT" >"$EVIDENCE/view-port.txt"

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
ready() {  # NAME N: wait (up to 20 min) for the Nth "ready" in the start log, and the live view
  local t0; t0="$(date +%s)"
  for _ in $(seq 240); do
    if [[ "$(K exec browser -- /bin/sh -c 'grep -c ", ready$" /profile/d07-start.log 2>/dev/null' </dev/null 2>/dev/null)" -ge "$2" ]] \
       && curl -s -m 3 -o /dev/null "http://127.0.0.1:$VIEW_PORT/vnc.html"; then break; fi
    # A VM that stopped (its start script failed) won't become ready: stop waiting.
    K inspect browser --json </dev/null 2>/dev/null | grep -q '"observedState" *: *"\(Stopped\|Failed\)"' && break
    sleep 5
  done
  echo $(( $(date +%s) - t0 )) >"$EVIDENCE/guest/$1.seconds"
}
create() {  # NAME
  kcase "$1" -- create browser --image "$IMAGE" --mode service --memory 4096 --cpus 2 --disk 16384 \
    --volume d07-profile:/profile --mount "$SHARE:/d07:ro" --publish "$VIEW_PORT:6080" \
    --host-service "127.0.0.1:$SITE_PORT" --wait --timeout 1800 -- /bin/bash /d07/start.sh
}
log() {  # NAME: the start log; if the VM has stopped, from a short-lived Alpine VM with the volume read-only
  if K exec browser -- /bin/sh -c 'cat /profile/d07-start.log' </dev/null >"$EVIDENCE/guest/log-$1.out" 2>/dev/null; then return; fi
  set +e
  { K create logreader --image docker.io/library/alpine:3 --mode service --volume d07-profile:/profile:ro \
      --wait --timeout 600 -- sleep 600 && K start logreader --wait --timeout 300 \
      && K exec logreader -- cat /profile/d07-start.log >"$EVIDENCE/guest/log-$1.out"
    K stop logreader --wait --timeout 120; K rm logreader --wait --timeout 120; } </dev/null 2>"$EVIDENCE/guest/log-$1.err" >/dev/null
  set -e
}
cookies() {  # NAME: Chromium's cookie stores on the volume, read from copies (the browser holds them open)
  gx "cookies-$1" 'for db in $(find /profile/chromium -name Cookies -type f 2>/dev/null); do
      cp "$db" /tmp/c.db; ls -l --time-style=+%T "$db"*; python3 -c "import sqlite3
c = sqlite3.connect(\"/tmp/c.db\")
print(c.execute(\"select host_key, name, expires_utc, is_persistent from cookies\").fetchall())"; done;
    ls -la --time-style=+%T /profile/chromium/Default 2>&1 | head -40'
}
state() {  # NAME: what an agent's setup leaves behind, read in the VM
  gx "$1" 'echo "sandbox=$(cat /profile/d07-sandbox.txt)"; stat -c "password=%a %U %s" /profile/vnc-password.txt;
    echo "chromiumRssKiB=$(ps -eo rss,args | awk "/[c]hrom/ {s+=\$1} END {print s}")"; free -m | sed -n 2p;
    awk "NR>1 && \$2 ~ /:2406\$/ {print \"devtools=\" \$2 \" state=\" \$4}" /proc/net/tcp'
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
kcase volume-create -- volume create d07-profile --size 2GiB --wait

# --- Phase 1: first start (packages installed), the probe, the screen, the live view.
date +%s >"$EVIDENCE/cases/create-1.began"
create create-1
kcase inspect-created -- inspect browser --json
kcase start-1 -- start browser --wait --timeout 1800
ready ready-1 1
log 1
kcase image-list -- image list --json
gx probe-1 "python3 /d07/probe.py 1 $SITE"
cookies 1
gx screen 'xwd -root -display :99 -silent -out /tmp/screen.xwd && ls -l /tmp/screen.xwd'
kcase cp-screen -- cp browser:/tmp/screen.xwd "$EVIDENCE/guest/screen.xwd"
kcase cp-page -- cp browser:/tmp/d07a-page.png "$EVIDENCE/guest/page.png"
python3 "$SCRIPT_DIR/d07a_liveview.py" "$VIEW_PORT" >"$EVIDENCE/liveview.json" 2>&1 || true
python3 -c 'import socket, sys
s = socket.socket(); s.settimeout(3)
try:
    s.connect(("127.0.0.1", 9222)); print("connected")
except OSError as e:
    print("refused", e.errno)' >"$EVIDENCE/mac-devtools.txt"
state state-1
kcase stats -- stats browser

# --- Phase 2: stop and start; the session and the packages remain.
kcase stop-1 -- stop browser --wait --timeout 300
kcase start-2 -- start browser --wait --timeout 1800
ready ready-2 2
log 2
cookies 2
gx probe-2 "python3 /d07/probe.py 2 $SITE"

# --- Phase 3: remove and create again with the same volume.
kcase stop-2 -- stop browser --wait --timeout 300
log 2-stopped
if [[ -n "${KOALA_D07A_FAST:-}" ]]; then  # iterating: phases 1 and 2 only
  kcase rm-2 -- rm browser --wait --timeout 300; kcase volume-rm -- volume rm d07-profile
  cleanup; trap - EXIT; echo "fast mode: phases 1-2 done"; exit 0
fi
kcase rm-1 -- rm browser --wait --timeout 300
create create-2
kcase start-3 -- start browser --wait --timeout 1800
ready ready-3 3
log 3
gx probe-3 "python3 /d07/probe.py 3 $SITE"
state state-3
gx start-log 'cat /profile/d07-start.log'

kcase stop-3 -- stop browser --wait --timeout 300
kcase rm-2 -- rm browser --wait --timeout 300
kcase volume-rm -- volume rm d07-profile
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
for WAITED in $(seq 0 20); do pgrep -f -- "--run-dir $RUN/rt/" >/dev/null || break; sleep 0.5; done
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" -name 'koala*' \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
date +%s >"$EVIDENCE/ended-epoch.txt"
pmset -g log 2>/dev/null | grep -E '^[0-9-]+ [0-9:]+ [+-][0-9]{4} (Sleep|DarkWake|Wake) ' >"$EVIDENCE/pmset-sleep.txt" || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_d07a.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
