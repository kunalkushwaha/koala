#!/bin/bash
# S01H: run this checkout's build (S01F's gVisor, S01G) in your Koala
# manager's slot for the overnight observation, as D07c's session.sh does
# for the X agent. Your own manager is set aside by `up` and restored by
# `down`.
#
#   session.sh up             build, set your manager aside, run this build
#   session.sh koala ARGS...  this build's koala CLI
#   session.sh env            the variables observe.sh needs, for eval
#   session.sh down           stop the build and its VMs, restore yours
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
RUN=/tmp/koala-s01h
STATE="$ROOT/.artifacts/s01h"
BACKUP="$STATE/user-manager-backup"
SOCK="$RUN/sock/manager.sock"
KOALA="$RUN/koala"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
ASIDE="$PLIST.s01h-aside"
JOB="gui/$(id -u)/dev.koala.manager"
K() { "$KOALA" --socket "$SOCK" "$@"; }
say() { echo "== $*"; }

up() {
  [[ -e "$RUN" ]] && { echo "already up ($RUN): use down first" >&2; exit 1; }
  if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
    echo "refusing: the lid is closed" >&2; exit 1
  fi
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
  export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s01h/clang-module-cache"
  export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s01h/swiftpm-module-cache"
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
    --tag koala-s01h-guest-builder "$ROOT/Experiments/F08/Guest" >"$STATE/guest-helper-build.txt" 2>&1
  docker rm -f koala-s01h-helper >/dev/null 2>&1 || true
  docker create --name koala-s01h-helper koala-s01h-guest-builder >/dev/null
  docker cp koala-s01h-helper:/koala-exec-status "$RUN/helper"
  docker cp koala-s01h-helper:/koala-transfer "$RUN/agents/koala-transfer"
  docker rm -f koala-s01h-helper >/dev/null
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

  git -C "$ROOT" rev-parse HEAD >"$STATE/build-commit.txt"
  say "this build is running ($(cat "$STATE/build-commit.txt")); now: eval \"\$($0 env)\"; scripts/s01h/observe.sh start"
}

down() {
  if [[ -x "$KOALA" && -S "$SOCK" ]]; then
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
  say "down: this build is stopped"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  koala) shift; K "$@" ;;
  env) printf 'export KOALA=%q KOALA_SOCKET=%q KOALA_MANAGER_LOG=%q\n' "$KOALA" "$SOCK" "$STATE/manager.log" ;;
  *) sed -n '2,10p' "$0" >&2; exit 2 ;;
esac
