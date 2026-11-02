#!/bin/bash
# C25 (#306, #311) on macOS: `--wait` sees a finished operation within
# 100 ms. A development manager is run directly (the user's own manager and
# ~/.koala/run are untouched); everything is this tree's release build except
# the CLI: KOALA_C25MAC_BEFORE_CLI is a release `koala` from before C25. One
# lean VM; ten rounds, each CLI in turn doing `start --wait` then
# `stop --wait`; the wall clock around each call is compared with the audit
# records' `vm.started` and `vm.stopped`.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#   KOALA_C25MAC_BEFORE_CLI=PATH [KOALA_C25MAC_HELPER=PATH] scripts/test-c25-mac.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
BEFORE_CLI="${KOALA_C25MAC_BEFORE_CLI:-}"
[[ -x "$BEFORE_CLI" ]] || { echo "FAIL KOALA_C25MAC_BEFORE_CLI is not an executable koala from before C25"; echo "RESULT: FAIL (0/1)"; exit 1; }
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c25mac/evidence/$STAMP"
BUILD="${KOALA_C25MAC_BUILD:-$ROOT/.artifacts/c25mac/build}"
RUN="/private/tmp/koala-c25mac-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c25mac/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c25mac/swiftpm-module-cache"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/c25mac/go-cache" GOMODCACHE="$ROOT/.artifacts/c25mac/go-mod" \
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
# The guest's exec-status helper, built as W08B2 does, or given prebuilt
# (KOALA_C25MAC_HELPER), so the run doesn't need Docker: Docker Desktop's VM
# can put the Mac under memory pressure, which closes VM admission.
if [[ -n "${KOALA_C25MAC_HELPER:-}" ]]; then
  cp "$KOALA_C25MAC_HELPER" "$RUN/helper"
else
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag koala-c25mac-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
  docker rm -f "koala-c25mac-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-c25mac-${TOKEN:0:8}" koala-c25mac-guest-builder >/dev/null
  docker cp "koala-c25mac-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
  docker rm -f "koala-c25mac-${TOKEN:0:8}" >/dev/null

fi
shasum -a 256 "$RUN/helper" >"$EVIDENCE/helper.sha256"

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

cp "$BEFORE_CLI" "$RUN/koala-before"
shasum -a 256 "$RUN/koala-before" "$KOALA" >"$EVIDENCE/clis.sha256"
"$RUN/koala-before" --version >"$EVIDENCE/before-version.txt" 2>&1 || true
"$KOALA" --version >"$EVIDENCE/after-version.txt" 2>&1 || true

"$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
MANAGER_PID=$!
for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && break; sleep 0.5; done
IMAGE="$REGISTRY/tools/busybox:v1"
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
timed() {  # LABEL CLI ARGS...: one CLI call, its wall clock in ms
  local label="$1" cli="$2"; shift 2
  local t0 t1 code
  t0=$(now_ms)
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$cli" --socket "$SOCK" "$@" </dev/null \
    >"$EVIDENCE/cli/$label.out" 2>"$EVIDENCE/cli/$label.err"
  code=$?
  set -e
  t1=$(now_ms)
  printf '%s\t%s\t%s\t%s\n' "$label" "$t0" "$t1" "$code" >>"$EVIDENCE/calls.tsv"
}
timed create "$KOALA" create c25 --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 \
  --disk 1024 --no-internet --wait --timeout 120
# A first start and stop, not counted: the first boot warms caches.
timed warm-start "$KOALA" start c25 --wait --timeout 300
timed warm-stop "$KOALA" stop c25 --wait --timeout 120
for round in $(seq -w 1 10); do
  for side in before after; do
    if [[ "$side" == before ]]; then cli="$RUN/koala-before"; else cli="$KOALA"; fi
    timed "$side-start-$round" "$cli" start c25 --wait --timeout 300
    sleep 1
    timed "$side-stop-$round" "$cli" stop c25 --wait --timeout 120
    sleep 1
  done
done
curl -sN --unix-socket "$SOCK" -H "Last-Event-ID: 0" "http://koala/v1/events?follow=false" >"$EVIDENCE/events.raw"
timed rm "$KOALA" rm c25
kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "${RUN#/private}/rt/" >"$EVIDENCE/strays-after.txt" || true
sw_vers >"$EVIDENCE/sw-vers.txt"; git -C "$ROOT" rev-parse HEAD >"$EVIDENCE/commit.txt"

python3 "$SCRIPT_DIR/validate_c25_mac.py" "$EVIDENCE" | tee "$EVIDENCE/validate.txt"
