#!/bin/bash
# C18 (#273) and C19 (#277) on macOS. A development manager is run directly
# (the user's own manager and ~/.koala/run are untouched), first preview.16's,
# then this build's, on the same state:
#   1. preview.16: two `koala run --rm` commands and a VM started and stopped
#      leave their run directories behind (#270);
#   2. this build: at startup it removes the finished runs' directories and
#      logs how many; a run's directory is gone when `run --rm` returns, and
#      when a VM stops; a stopped VM's console can still be read;
#   3. C19: 60 short `koala run --rm` commands, four at a time: each prints
#      its line.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#   scripts/test-c18-c19-mac.sh   KOALA_PREVIEW16_DIR: preview.16's binaries (default: the installed ones)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
# preview.16's binaries, for the upgrade: only copied, never changed.
P16="${KOALA_PREVIEW16_DIR:-$HOME/Library/Application Support/Koala/versions/0.1.0-preview.16}"
for need in koala-manager KoalaNet.app/Contents/MacOS/koala-net KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor; do
  [[ -e "$P16/$need" ]] || { echo "FAIL preview.16's $need is not in $P16 (set KOALA_PREVIEW16_DIR)"; echo "RESULT: FAIL (0/1)"; exit 1; }
done
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c18c19mac/evidence/$STAMP"
BUILD="${KOALA_C18C19MAC_BUILD:-$ROOT/.artifacts/c18c19mac/build}"
RUN="/private/tmp/koala-c18c19mac-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$EVIDENCE/c19" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c18c19mac/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c18c19mac/swiftpm-module-cache"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/c18c19mac/go-cache" GOMODCACHE="$ROOT/.artifacts/c18c19mac/go-mod" \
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
  --tag koala-c18c19mac-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-c18c19mac-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-c18c19mac-${TOKEN:0:8}" koala-c18c19mac-guest-builder >/dev/null
docker cp "koala-c18c19mac-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-c18c19mac-${TOKEN:0:8}" >/dev/null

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

# preview.16 (checked above): its manager signed as this harness signs one,
# its own helper apps.
mkdir -p "$RUN/p16"
cp "$P16/koala-manager" "$RUN/p16/koala-manager"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$RUN/p16/koala-manager"
cp -R "$P16/KoalaNet.app" "$P16/KoalaImageExtractor.app" "$RUN/p16/"
shasum -a 256 "$P16/koala-manager" >"$EVIDENCE/p16-manager.sha256"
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

rundirs() { ls -1 "$RUN/rt" 2>/dev/null | sort; }

# 1. preview.16: finished runs' directories stay (#270).
manager "$RUN/p16/koala-manager" "$RUN/p16/KoalaNet.app/Contents/MacOS/koala-net" \
  "$RUN/p16/KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor" manager-p16.log
rundirs >"$EVIDENCE/rt-0.txt"
cli p16-run1 run --rm --profile lean --image "$IMAGE" -- /bin/sh -c 'echo p16-one'
cli p16-run2 run --rm --profile lean --image "$IMAGE" -- /bin/sh -c 'echo p16-two'
cli kept-create create kept --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 --disk 1024 \
  --no-internet --wait --timeout 120
rundirs >"$EVIDENCE/rt-p16-before-start.txt"
cli kept-start start kept --wait --timeout 600
rundirs >"$EVIDENCE/rt-p16-running.txt"
cli kept-stop stop kept --wait --timeout 120
rundirs >"$EVIDENCE/rt-p16.txt"
KEPT_RUN=$(comm -13 "$EVIDENCE/rt-p16-before-start.txt" "$EVIDENCE/rt-p16-running.txt" | head -1)
echo "$KEPT_RUN" >"$EVIDENCE/kept-run.txt"

# 2. This build, on the same state: startup removes the finished runs' directories.
manager "$MANAGER" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$APP/Contents/MacOS/koala-image-extractor" manager.log
sleep 2
rundirs >"$EVIDENCE/rt-new-startup.txt"
grep -E "removed [0-9]+ finished run director" "$EVIDENCE/manager.log" >"$EVIDENCE/startup-removed.txt" || true
cli kept-logs logs kept --serial --run "$KEPT_RUN"
# A run's directory is gone when `run --rm` returns...
rundirs >"$EVIDENCE/rt-before-run.txt"
cli new-run run --rm --profile lean --image "$IMAGE" -- /bin/sh -c 'echo new-one'
rundirs >"$EVIDENCE/rt-after-run.txt"
# ...and when a VM stops; its console can still be read.
cli fresh-create create fresh --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 --disk 1024 \
  --no-internet --wait --timeout 120
rundirs >"$EVIDENCE/rt-fresh-before-start.txt"
cli fresh-start start fresh --wait --timeout 600
rundirs >"$EVIDENCE/rt-fresh-running.txt"
FRESH_RUN=$(comm -13 "$EVIDENCE/rt-fresh-before-start.txt" "$EVIDENCE/rt-fresh-running.txt" | head -1)
echo "$FRESH_RUN" >"$EVIDENCE/fresh-run.txt"
cli fresh-stop stop fresh --wait --timeout 120
sleep 2
rundirs >"$EVIDENCE/rt-fresh-stopped.txt"
cli fresh-logs logs fresh --serial --run "$FRESH_RUN"

# 3. C19: 60 short commands, four at a time; each must print its line.
export KOALA RUN SOCK IMAGE EVIDENCE
seq 60 | xargs -P 4 -I{} /bin/sh -c 'HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" \
  run --rm --profile lean --image "$IMAGE" -- /bin/sh -c "echo one-line-{}" </dev/null \
  >"$EVIDENCE/c19/{}.out" 2>"$EVIDENCE/c19/{}.err"; echo $? >"$EVIDENCE/c19/{}.exit"'
sleep 2
rundirs >"$EVIDENCE/rt-end.txt"

for vm in kept fresh; do cli "$vm-rm" rm "$vm"; done
kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "${RUN#/private}/rt/" >"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_c18_c19_mac.py" "$EVIDENCE" | tee "$EVIDENCE/validate.txt"
