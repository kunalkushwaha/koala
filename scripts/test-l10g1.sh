#!/bin/bash
# L10G1 (L9): on macOS a VM's share may not reach Koala's install root. A
# development manager is run directly (the user's own manager keeps
# dev.koala.manager), with its manager.json in a run directory laid out as an
# install root (versions/, logs/). `koala create --mount SRC:/mnt/x:rw --wait`
# is tried for the root, versions/, downloads/, logs/ and the root's parent,
# which must be refused (GRANT_REQUIRED), and for an unrelated directory and
# one beside manager.json (as other harnesses share), which must be accepted. With KOALA_L10G1_EXPECT=gap (the code before the fix), the share
# of versions/ is expected to be accepted, and a guest writes into it.
# Prints one PASS or FAIL line per check and a RESULT line.
#   scripts/test-l10g1.sh            KOALA_L10G1_EXPECT=fixed|gap (default fixed)
set -euo pipefail
umask 077
EXPECT="${KOALA_L10G1_EXPECT:-fixed}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/l10g1/evidence/$EXPECT-$STAMP"
BUILD="${KOALA_L10G1_BUILD:-$ROOT/.artifacts/l10g1/build}"
RUN="/private/tmp/koala-l10g1-${TOKEN:0:8}"
SHARE="/private/tmp/koala-l10g1-share-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$RUN/home" "$SHARE"
chmod 700 "$EVIDENCE" "$RUN" "$SHARE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/l10g1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/l10g1/swiftpm-module-cache"
REGISTRY_PID=""; MANAGER_PID=""
cleanup() {
  [[ -n "$MANAGER_PID" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -9 -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" >/dev/null 2>&1 || true
  rm -rf "$RUN" "$SHARE"
}
trap cleanup EXIT INT TERM
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-before.txt" || true

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/l10g1/go-cache" GOMODCACHE="$ROOT/.artifacts/l10g1/go-mod" \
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
  --tag koala-l10g1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-l10g1-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-l10g1-${TOKEN:0:8}" koala-l10g1-guest-builder >/dev/null
docker cp "koala-l10g1-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-l10g1-${TOKEN:0:8}" >/dev/null

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
# The run directory is laid out as an install root: manager.json beside
# versions/ (with a stand-in manager binary) and logs/.
mkdir -p "$RUN/versions/0.1.0-l10g1" "$RUN/downloads" "$RUN/logs" "$RUN/share"
cp "$MANAGER" "$RUN/versions/0.1.0-l10g1/koala-manager"
shasum -a 256 "$RUN/versions/0.1.0-l10g1/koala-manager" | awk '{print $1}' >"$EVIDENCE/versions-manager-before.txt"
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

"$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
MANAGER_PID=$!
for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && break; sleep 0.5; done
cli() {  # NAME ARGS...: the real CLI, with a private home, stdin not a terminal
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" </dev/null \
    >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
try() {  # NAME SOURCE: create a VM with a read-write share of SOURCE
  cli "create-$1" create "l10g1-$1" --image "$REGISTRY/tools/busybox:v1" --mode environment --profile lean \
    --cpus 1 --memory 512 --disk 1024 --mount "$2:/mnt/x:rw" --wait --timeout 120
  # The operation's record holds the refusal's message (the CLI prints its code).
  local operation
  operation="$(sed -n 's/^accepted operation \([0-9a-f-]*\).*/\1/p' "$EVIDENCE/cli/create-$1.err" | head -1)"
  [[ -n "$operation" ]] && curl -s --unix-socket "$SOCK" "http://koala/v1/operations/$operation" \
    >"$EVIDENCE/cli/create-$1.operation.json" || true
}
try versions "$RUN/versions"
try root "$RUN"
try downloads "$RUN/downloads"
try logs "$RUN/logs"
try beside "$RUN/share"
try parent "$(dirname "$RUN")"
try unrelated "$SHARE"
if [[ "$EXPECT" == gap && "$(cat "$EVIDENCE/cli/create-versions.exit")" == 0 ]]; then
  cli start-versions start l10g1-versions --wait --timeout 300
  cli guest-write exec l10g1-versions -- /bin/sh -c \
    'echo replaced >/mnt/x/0.1.0-l10g1/koala-manager && echo planted >/mnt/x/planted && ls -l /mnt/x /mnt/x/0.1.0-l10g1'
  cli stop-versions stop l10g1-versions --wait --timeout 120
fi
shasum -a 256 "$RUN/versions/0.1.0-l10g1/koala-manager" | awk '{print $1}' >"$EVIDENCE/versions-manager-after.txt"
[[ -f "$RUN/versions/planted" ]] && cat "$RUN/versions/planted" >"$EVIDENCE/versions-planted.txt" || true
for name in versions root downloads logs beside parent unrelated; do
  [[ "$(cat "$EVIDENCE/cli/create-$name.exit")" == 0 ]] && cli "rm-$name" rm "l10g1-$name"
done
kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "--run-dir $RUN/rt/" >"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_l10g1.py" "$EVIDENCE" "$EXPECT" | tee "$EVIDENCE/validate.txt"
