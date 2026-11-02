#!/bin/bash
# C26 (#309, #315) on macOS: a runtime is verified once and remembered.
# A development manager is run directly (the user's own manager and
# ~/.koala/run are untouched); everything is this tree's release build except
# the manager of the first phase: KOALA_C26MAC_BEFORE_MANAGER is a release
# `koala-manager` from before C26. On one state: a lean and a full VM, each
# started once to warm up, then ten timed `start --wait` (and stops) per
# profile with the old manager, then the same with this one. Then
# `ARTIFACT_ROOT/verified/`'s modes, and a byte changed in place in a lean
# runtime file: the next start must be refused, and pass once restored.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#   KOALA_C26MAC_BEFORE_MANAGER=PATH [KOALA_C26MAC_HELPER=PATH] scripts/test-c26-mac.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
BEFORE_MANAGER="${KOALA_C26MAC_BEFORE_MANAGER:-}"
[[ -x "$BEFORE_MANAGER" ]] || { echo "FAIL KOALA_C26MAC_BEFORE_MANAGER is not an executable koala-manager from before C26"; echo "RESULT: FAIL (0/1)"; exit 1; }
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c26mac/evidence/$STAMP"
BUILD="${KOALA_C26MAC_BUILD:-$ROOT/.artifacts/c26mac/build}"
RUN="/private/tmp/koala-c26mac-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c26mac/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c26mac/swiftpm-module-cache"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/c26mac/go-cache" GOMODCACHE="$ROOT/.artifacts/c26mac/go-mod" \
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
# (KOALA_C26MAC_HELPER), so the run doesn't need Docker: Docker Desktop's VM
# can put the Mac under memory pressure, which closes VM admission.
if [[ -n "${KOALA_C26MAC_HELPER:-}" ]]; then
  cp "$KOALA_C26MAC_HELPER" "$RUN/helper"
else
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag koala-c26mac-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
  docker rm -f "koala-c26mac-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-c26mac-${TOKEN:0:8}" koala-c26mac-guest-builder >/dev/null
  docker cp "koala-c26mac-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
  docker rm -f "koala-c26mac-${TOKEN:0:8}" >/dev/null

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

cp "$BEFORE_MANAGER" "$RUN/koala-manager-before"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$RUN/koala-manager-before"
shasum -a 256 "$BEFORE_MANAGER" "$MANAGER" >"$EVIDENCE/managers.sha256"
ARTIFACTS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["artifactRoot"])' "$RUN/manager.json")"
echo "$ARTIFACTS" >"$EVIDENCE/artifact-root.txt"

manager() {  # BINARY LOG: (re)start the manager on the same state
  if [[ -n "$MANAGER_PID" ]]; then kill "$MANAGER_PID" >/dev/null 2>&1 || true; wait "$MANAGER_PID" 2>/dev/null || true; fi
  "$1" --config "$RUN/manager.json" >>"$EVIDENCE/$2" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && break; sleep 0.5; done
}
IMAGE="$REGISTRY/tools/busybox:v1"
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
timed() {  # LABEL ARGS...: one CLI call, its wall clock in ms
  local label="$1"; shift
  local t0 t1 code
  t0=$(now_ms)
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" </dev/null \
    >"$EVIDENCE/cli/$label.out" 2>"$EVIDENCE/cli/$label.err"
  code=$?
  set -e
  t1=$(now_ms)
  printf '%s\t%s\t%s\t%s\n' "$label" "$t0" "$t1" "$code" >>"$EVIDENCE/calls.tsv"
}
records() {  # NAME: the verified/ directory's entries and modes (none before C26)
  { stat -f '%Sp %Su %N' "$ARTIFACTS/verified" 2>&1 || true
    { find "$ARTIFACTS/verified" -type f -exec stat -f '%Sp %Su %N' {} + 2>/dev/null || true; } | sort; } \
    >"$EVIDENCE/verified-$1.txt"
}
phase() {  # SIDE: a warm-up start and stop per VM, then ten timed rounds
  local side="$1"
  for vm in lean full; do
    timed "$side-warm-start-$vm" start "$vm" --wait --timeout 600
    timed "$side-warm-stop-$vm" stop "$vm" --wait --timeout 300
  done
  for round in $(seq -w 1 10); do
    for vm in lean full; do
      timed "$side-start-$vm-$round" start "$vm" --wait --timeout 600
      sleep 1
      timed "$side-stop-$vm-$round" stop "$vm" --wait --timeout 300
      sleep 1
    done
  done
}

# 1. Before C26: every start hashes every runtime file.
manager "$RUN/koala-manager-before" manager-before.log
timed create-lean create lean --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 \
  --disk 1024 --no-internet --wait --timeout 120
timed create-full create full --catalog fixture-full --mode environment --wait --timeout 300
records before
phase before

# 2. This build: the first start hashes and records, later ones reuse it.
manager "$MANAGER" manager.log
phase after
records after

# 3. A byte changed in place in the lean kernel (Kata's, pinned; only the lean
#    bundle has it): the next start must be refused, and pass once restored.
KERNEL_SHA=67bac9f416af4cdc9b151e4ba4962d6515e0ad7acc53816761cf964aa6af6ea0
BLOB="$(find "$ARTIFACTS" -path "$ARTIFACTS/verified" -prune -o -type f -name "$KERNEL_SHA" -print | head -1)"
echo "$BLOB" >"$EVIDENCE/tampered-file.txt"
if [[ -n "$BLOB" ]]; then
  cp -p "$BLOB" "$RUN/kernel-saved"
  stat -f '%i %z %m %c' "$BLOB" >"$EVIDENCE/tampered-stat-before.txt"
  python3 - "$BLOB" <<'PY'
import sys
with open(sys.argv[1], "r+b") as f:  # one byte, in place: same inode and size
    f.seek(4096); b = f.read(1); f.seek(4096); f.write(bytes([b[0] ^ 0xff]))
PY
  stat -f '%i %z %m %c' "$BLOB" >"$EVIDENCE/tampered-stat-after.txt"
  shasum -a 256 "$BLOB" | awk '{print $1}' >"$EVIDENCE/tampered-sha.txt"
  timed tampered-start start lean --wait --timeout 300
  timed tampered-stop stop lean --wait --timeout 120
  cat "$RUN/kernel-saved" >"$BLOB"   # restored in place
  shasum -a 256 "$BLOB" | awk '{print $1}' >"$EVIDENCE/restored-sha.txt"
  sleep 3   # past C26's 2 s racily-clean window, so the restored file is recorded
  timed restored-start start lean --wait --timeout 300
  timed restored-stop stop lean --wait --timeout 300
fi
records end
timed inspect-lean inspect lean --json

for vm in lean full; do timed "rm-$vm" rm "$vm"; done
kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "${RUN#/private}/rt/" >"$EVIDENCE/strays-after.txt" || true
sw_vers >"$EVIDENCE/sw-vers.txt"; git -C "$ROOT" rev-parse HEAD >"$EVIDENCE/commit.txt"

python3 "$SCRIPT_DIR/validate_c26_mac.py" "$EVIDENCE" | tee "$EVIDENCE/validate.txt"
