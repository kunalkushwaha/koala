#!/bin/bash
# D07c: a session with your X account in D07a's browser VM, with D07b's agent
# and your local Ollama as the model (see docs/tasks/D07.md, "D07c in
# detail"). This checkout's build runs in your Koala manager's slot; your own
# manager is set aside by `up` and restored by `down`.
#
#   session.sh up            build, set up, create and start the VM; print the live view
#   session.sh password      the live view's password
#   session.sh check         read the timeline once with the agent's code (no agent running)
#   session.sh refresh       copy this checkout's agent (and check.py, start.sh) into the VM's share
#   session.sh config FILE   install the agent's settings; it starts within 5 s
#   session.sh logs [N]      the agent's last N log lines, its drafts and its posts
#   session.sh stop-agent    the stop file: the agent ends within a round
#   session.sh restart       koala stop, then start
#   session.sh down          remove the VM and its profile; restore your manager
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
RUN=/tmp/koala-d07c
STATE="$ROOT/.artifacts/d07c"
BACKUP="$STATE/user-manager-backup"
SOCK="$RUN/sock/manager.sock"
KOALA="$RUN/koala"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
ASIDE="$PLIST.d07c-aside"
JOB="gui/$(id -u)/dev.koala.manager"
VM=xagent; VOLUME=xagent-profile
OLLAMA=127.0.0.1:11434
K() { "$KOALA" --socket "$SOCK" "$@"; }
q() { K exec "$VM" -- /bin/bash -c "$1" </dev/null; }
say() { echo "== $*"; }

up() {
  [[ -e "$RUN" ]] && { echo "already up ($RUN): use down first" >&2; exit 1; }
  if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
    echo "refusing: the lid is closed" >&2; exit 1
  fi
  curl -s -m 3 "http://$OLLAMA/api/tags" >/dev/null || { echo "refusing: Ollama isn't answering on $OLLAMA" >&2; exit 1; }
  [[ -e "$ASIDE" ]] && { echo "refusing: $ASIDE exists (a previous session's); restore it first" >&2; exit 1; }
  mkdir -p "$STATE"

  # --- Your own manager: set aside only when it isn't running (so no VM is up).
  if [[ -e "$PLIST" ]]; then
    if launchctl print "$JOB" 2>/dev/null | grep -q "state = running"; then
      echo "refusing: your Koala manager is running; stop it (koala system stop) first" >&2; exit 1
    fi
    mkdir -p "$BACKUP"; cp -p "$PLIST" "$BACKUP/dev.koala.manager.plist"
    (cd "$BACKUP" && shasum -a 256 dev.koala.manager.plist >sha256.txt)
    if launchctl print "$JOB" >/dev/null 2>&1; then echo loaded >"$BACKUP/state.txt"; launchctl bootout "$JOB"
    else echo "not loaded" >"$BACKUP/state.txt"; fi
    mv "$PLIST" "$ASIDE"
    say "your manager is set aside ($(cat "$BACKUP/state.txt")); down restores it"
  elif launchctl print "$JOB" >/dev/null 2>&1; then
    echo "refusing: dev.koala.manager is loaded with no plist" >&2; exit 1
  fi

  # --- This checkout's build, set up as D07b's harness does (B01A3's setup).
  mkdir -p "$RUN/share" "$RUN/agents"; chmod 700 "$RUN"
  local F02="$ROOT/.artifacts/f02/runtime" F08="$ROOT/.artifacts/f08/runtime"
  local TOOLS="$ROOT/.artifacts/guest-tools/62e2810e33b6" BUILD="$ROOT/.artifacts/w02c/build"
  export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/d07c/clang-module-cache"
  export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/d07c/swiftpm-module-cache"
  say "building"
  for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor koala-broker; do
    swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
      -c release --product "$product" 2>&1 | tail -1
  done
  local REL="$BUILD/arm64-apple-macosx/release" FIXTURE="$RUN/fixture" MANAGER="$RUN/koala-manager"
  GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
    go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
  cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"
  cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
  codesign --force --sign - --identifier dev.koala.manager \
    --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER" 2>/dev/null
  codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
    --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE" 2>/dev/null
  bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app" >/dev/null
  cp "$REL/koala-broker" "$RUN/koala-broker"
  bash "$ROOT/scripts/koala-broker-app.sh" "$RUN/koala-broker" "$RUN/KoalaBroker.app" >/dev/null
  local APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"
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
    --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP" 2>/dev/null
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag koala-d07c-guest-builder "$ROOT/Experiments/F08/Guest" >"$STATE/guest-helper-build.txt" 2>&1
  docker rm -f koala-d07c-helper >/dev/null 2>&1 || true
  docker create --name koala-d07c-helper koala-d07c-guest-builder >/dev/null
  docker cp koala-d07c-helper:/koala-exec-status "$RUN/helper"
  docker cp koala-d07c-helper:/koala-transfer "$RUN/agents/koala-transfer"
  docker rm -f koala-d07c-helper >/dev/null
  "$ROOT/scripts/prepare-f08.sh" >"$STATE/prepare-f08.txt" 2>&1
  KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" \
    "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
  python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" \
    "$RUN/KoalaBroker.app/Contents/MacOS/koala-broker" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
c["networkHelper"] = sys.argv[2]; c["brokerHelper"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
  python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$STATE/manager.log" <<'PY'
import plistlib, sys
plist, manager, config, log = sys.argv[1:5]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log}, handle)
PY
  chmod 644 "$PLIST"
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  K system start --timeout 120 >/dev/null

  # --- The VM: D07a's image and start script, D07b's agent, your Ollama.
  cp "$ROOT/scripts/d07a/start.sh" "$ROOT/scripts/d07b/xagent.py" "$SCRIPT_DIR/check.py" "$RUN/share/"
  chmod -R go+rX "$RUN/share"
  local SHARE HUB_TOKEN DIGEST VIEW_PORT=6080
  SHARE="$(cd "$RUN/share" && pwd -P)"
  HUB_TOKEN="$(curl -s -m 30 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull' \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
  DIGEST="$(curl -sI -m 30 -H "Authorization: Bearer $HUB_TOKEN" -H 'Accept: application/vnd.oci.image.index.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/library/debian/manifests/trixie-slim" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
  unset HUB_TOKEN
  lsof -nP -iTCP:$VIEW_PORT -sTCP:LISTEN >/dev/null 2>&1 && \
    VIEW_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  echo "$VIEW_PORT" >"$RUN/view-port"
  say "creating the VM (debian:trixie-slim@$DIGEST)"
  K volume create "$VOLUME" --size 2GiB --wait >/dev/null
  K create "$VM" --image "docker.io/library/debian@$DIGEST" --mode service --memory 4096 --cpus 4 --disk 6144 \
    --volume "$VOLUME:/profile" --mount "$SHARE:/d07:ro" --publish "$VIEW_PORT:6080" \
    --host-service "$OLLAMA" --env "OPENAI_BASE_URL=http://host-1.koala.internal:11434/v1" --env "OPENAI_API_KEY=ollama" \
    --wait --timeout 1800 -- /bin/bash /d07/start.sh >/dev/null
  K start "$VM" --wait --timeout 1800 >/dev/null
  say "installing Chromium in the VM on its first start (about a minute)"
  for _ in $(seq 240); do
    [[ "$(q 'grep -c ", ready$" /profile/d07-start.log' 2>/dev/null || true)" -ge 1 ]] && break
    sleep 5
  done
  q 'grep -E "^(chromium|packages)" /profile/d07-start.log | tail -3'
  say "live view: http://127.0.0.1:$VIEW_PORT/vnc.html?autoconnect=1&resize=scale"
  say "its password: bash $0 password"
}

down() {
  if [[ -x "$KOALA" && -S "$SOCK" ]]; then
    K stop "$VM" --wait --timeout 300 >/dev/null 2>&1 || true
    K rm "$VM" --wait --timeout 300 >/dev/null 2>&1 || true
    K volume rm "$VOLUME" >/dev/null 2>&1 || true
    K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
  fi
  launchctl bootout "$JOB" >/dev/null 2>&1 || true
  rm -f "$PLIST"
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  if [[ -e "$ASIDE" ]]; then
    mv "$ASIDE" "$PLIST"; chmod 644 "$PLIST"
    [[ "$(cat "$BACKUP/state.txt")" == loaded ]] && launchctl bootstrap "gui/$(id -u)" "$PLIST"
    (cd "$BACKUP" && cp "$PLIST" ./restored.plist && shasum -a 256 restored.plist | awk '{print $1}' >restored.sha256 \
      && [[ "$(awk '{print $1}' sha256.txt)" == "$(cat restored.sha256)" ]] && rm restored.plist) \
      && say "your manager is restored as found ($(cat "$BACKUP/state.txt"))" \
      || { echo "WARNING: the restored plist differs from the backup in $BACKUP" >&2; exit 1; }
  fi
  rm -rf "$RUN"
  say "down: the VM and its profile are removed"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  password) q 'cat /profile/vnc-password.txt' ;;
  check)
    if q 'pgrep -f "python3 /d07/[x]agent.py" >/dev/null'; then echo "the agent is running: stop-agent first" >&2; exit 1; fi
    q 'python3 /d07/check.py /d07/xagent.py' ;;
  config)
    [[ -f "${2:-}" ]] || { echo "usage: $0 config FILE" >&2; exit 2; }
    python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$2"
    cp "$2" "$RUN/share/config.json"; chmod go+r "$RUN/share/config.json"
    q 'mkdir -p /profile/xagent && cp /d07/config.json /profile/xagent/config.json && rm -f /profile/xagent/STOP'
    say "installed; the agent starts within 5 s" ;;
  logs)
    q "tail -n ${2:-30} /profile/xagent/agent.log 2>/dev/null; echo '-- drafts:'; tail -n 10 /profile/xagent/drafts.jsonl 2>/dev/null;
       echo '-- posted:'; cat /profile/xagent/posted.jsonl 2>/dev/null; true" ;;
  refresh)  # the agent reads its file when it starts; start.sh, when the VM starts
    cp "$ROOT/scripts/d07a/start.sh" "$ROOT/scripts/d07b/xagent.py" "$SCRIPT_DIR/check.py" "$RUN/share/"
    chmod -R go+rX "$RUN/share"; say "refreshed: restart the agent (stop-agent, then config) to use it" ;;
  stop-agent) q 'touch /profile/xagent/STOP' && say "the agent stops within a round" ;;
  restart) K stop "$VM" --wait --timeout 300 >/dev/null && K start "$VM" --wait --timeout 1800 >/dev/null && say restarted ;;
  *) sed -n '2,15p' "$0" >&2; exit 2 ;;
esac
