#!/bin/bash
# C15 (#262) and C15A (#268) on macOS. A development manager is run directly
# (the user's own manager keeps dev.koala.manager), first preview.16's, then
# this build's, on the same state:
#   1. preview.16: a lean VM `old` with a volume, marked; a full disk on the
#      old worker (`oldfull`), for comparison;
#   2. this build: `old` starts and reads its marks; its resolver file;
#   3. a new VM `fresh`: the resolver file and hostname at boot, after an
#      edit and after a symlink; the blank template's size on disk;
#   4. a full disk: the fill ends lost, the VM Failed; started again it
#      boots, a command frees space, the next one runs.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#   scripts/test-c15-mac.sh       KOALA_PREVIEW16_DIR: preview.16's binaries (default: the installed ones)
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
EVIDENCE="$ROOT/.artifacts/c15mac/evidence/$STAMP"
BUILD="${KOALA_C15MAC_BUILD:-$ROOT/.artifacts/c15mac/build}"
RUN="/private/tmp/koala-c15mac-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$EVIDENCE/full" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c15mac/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c15mac/swiftpm-module-cache"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/c15mac/go-cache" GOMODCACHE="$ROOT/.artifacts/c15mac/go-mod" \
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
  --tag koala-c15mac-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-c15mac-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-c15mac-${TOKEN:0:8}" koala-c15mac-guest-builder >/dev/null
docker cp "koala-c15mac-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-c15mac-${TOKEN:0:8}" >/dev/null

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
# C15A: the resolver file as the guest sees it, the hostname, and nslookup.
resolv() { cli "$2" exec "$1" -- /bin/sh -c "cat /etc/resolv.conf; echo ---; stat -c \"inode=%i mtime=%Y\" /etc/resolv.conf; if [ -L /etc/resolv.conf ]; then echo kind=link; else echo kind=file; fi; echo hostname=\$(hostname) hostfile=\$(cat /etc/hostname); nslookup -timeout=2 -retry=1 example.com 2>&1 | head -4"; }
fill_and_exec() {  # VM NAME [next]: fill the disk; (next) then a command whose result can't be written
  local start=$(date +%s)
  tmo 120 env HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec "$1" --result-file "$EVIDENCE/full/$2-fill-result.json" -- /bin/sh -c "dd if=/dev/zero of=/fill bs=1M 2>/dev/null; i=0; while echo x >/fill-\$i 2>/dev/null; do i=\$((i+1)); done; sync; df -k /; echo small_files=\$i" </dev/null >"$EVIDENCE/full/$2-fill.out" 2>&1 && code=0 || code=$?
  echo "exit=$code seconds=$(( $(date +%s) - start ))" >"$EVIDENCE/full/$2-fill.txt"
  [ "${3:-}" = next ] || return 0
  start=$(date +%s)
  tmo 90 env HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec "$1" --result-file "$EVIDENCE/full/$2-result.json" -- /bin/sh -c true </dev/null >"$EVIDENCE/full/$2-exec.out" 2>&1 && code=0 || code=$?
  echo "exit=$code seconds=$(( $(date +%s) - start ))" >"$EVIDENCE/full/$2-exec.txt"
}
vmstate() { K inspect "$1" --json 2>/dev/null | python3 -c 'import json,sys; b=json.load(sys.stdin); b=b.get("vm", b); print(b.get("observedState") or "")' 2>/dev/null; }

# 1. preview.16: unjournaled disks.
manager "$RUN/p16/koala-manager" "$RUN/p16/KoalaNet.app/Contents/MacOS/koala-net" \
  "$RUN/p16/KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor" manager-p16.log
cli oldvol-create volume create oldvol --size 256MiB
cli old-create create old --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 --disk 1024 \
  --volume oldvol:/data --wait --timeout 120
cli old-start start old --wait --timeout 600
cli old-mark exec old -- /bin/sh -c "echo made-by-preview16 > /mark && echo vol-by-preview16 > /data/mark && sync"
resolv old old-resolv-old
cli old-stop stop old --wait --timeout 120
cli oldfull-create create oldfull --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 \
  --disk 256 --no-internet --wait --timeout 120
cli oldfull-start start oldfull --wait --timeout 600
fill_and_exec oldfull oldfull next
cli oldfull-stop stop oldfull --wait --timeout 120
cli oldfull-restart start oldfull --wait --timeout 300
cli oldfull-stop2 stop oldfull --wait --timeout 120
cli oldfull-rm rm oldfull

# 2. This build, on the same state (an upgrade).
manager "$MANAGER" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$APP/Contents/MacOS/koala-image-extractor" manager.log
cli old-start-new start old --wait --timeout 600
cli old-read exec old -- /bin/sh -c "cat /mark /data/mark && echo after-upgrade > /mark2 && cat /mark2"
resolv old old-resolv-new
cli old-stop-new stop old --wait --timeout 120

# 3. A new VM: the resolver file and hostname (C15A); the blank template.
cli fresh-create create fresh --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 --disk 1024 \
  --wait --timeout 120
cli fresh-start start fresh --wait --timeout 600
resolv fresh fresh-resolv1
cli fresh-edit exec fresh -- /bin/sh -c "echo nameserver 192.0.2.53 > /etc/resolv.conf"
cli fresh-stop-a stop fresh --wait --timeout 120
cli fresh-start-b start fresh --wait --timeout 600
resolv fresh fresh-resolv2
cli fresh-link exec fresh -- /bin/sh -c "rm /etc/resolv.conf && ln -s /run/none/resolv.conf /etc/resolv.conf"
cli fresh-stop-b stop fresh --wait --timeout 120
cli fresh-start-c start fresh --wait --timeout 600
resolv fresh fresh-resolv3
cli fresh-stop stop fresh --wait --timeout 120
# The blank templates: the journaled format, and (F_PUNCHHOLE) the size on disk.
find "$RUN/roots" -path "*templates*" -name "*.ext4" -exec ls -ls {} + >"$EVIDENCE/templates.txt" 2>&1
find "$RUN/roots" -path "*templates*" -name "*.ext4" -exec du -k {} + >"$EVIDENCE/templates-du.txt" 2>&1

# 4. A full disk, with this build.
cli full-create create full --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 512 --disk 256 \
  --no-internet --wait --timeout 120
cli full-start start full --wait --timeout 600
touch "$EVIDENCE/full/before-fill.stamp"
fill_and_exec full full
for _ in $(seq 60); do case "$(vmstate full)" in Running|Starting|Stopping|running|starting|stopping) sleep 0.5 ;; *) break ;; esac; done
cli full-state inspect full --json
touch "$EVIDENCE/full/before-restart.stamp"
cli full-restart start full --wait --timeout 300
for f in serial.log worker.stderr; do
  p=$(find "$RUN" -name "$f" -newer "$EVIDENCE/full/before-restart.stamp" 2>/dev/null | head -1)
  [ -n "$p" ] && tail -c 12000 "$p" >"$EVIDENCE/full/full-restart-$f"
done
tmo 90 env HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec full \
  --result-file "$EVIDENCE/full/full-free-result.json" -- /bin/sh -c "rm -f /fill /fill-*; sync; df -k /" \
  </dev/null >"$EVIDENCE/full/full-free.out" 2>&1 && code=0 || code=$?; echo "exit=$code" >"$EVIDENCE/full/full-free.txt"
tmo 90 env HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec full \
  --result-file "$EVIDENCE/full/full-after-result.json" -- /bin/sh -c true \
  </dev/null >"$EVIDENCE/full/full-after.out" 2>&1 && code=0 || code=$?; echo "exit=$code" >"$EVIDENCE/full/full-after.txt"
cli full-stop stop full --wait --timeout 120

for vm in full fresh old; do cli "$vm-rm" rm "$vm"; done
cli oldvol-rm volume rm oldvol
kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "${RUN#/private}/rt/" >"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_c15_mac.py" "$EVIDENCE" | tee "$EVIDENCE/validate.txt"
