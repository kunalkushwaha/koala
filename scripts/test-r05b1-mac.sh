#!/bin/bash
# MAC08 (R05B1 on the Mac, #322): one lean kernel on Virtualization.framework,
# measured as L18 measured it on KVM, so the two kernels (Kata's prebuilt
# 6.12, ours 6.18.60) and the two platforms compare. A development manager is
# run directly (the user's own manager and ~/.koala are untouched); the lean
# runtime is KOALA_F02_ARTIFACTS, prepared with the kernel under test.
#   1. a lean VM (1 vCPU, 256 MiB, the network on): a warm-up start, then 20
#      timed `start --wait`, each with the kernel's boot time from the console;
#   2. three boots: guest memory at 30, 60 and 120 s;
#   3. the boot disks' readahead, the CPU features the guest sees;
#   4. functional: exec, DNS, a TCP fetch, 4 MiB copied in and out.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#   KOALA_R05B1MAC_LABEL=kata|ours KOALA_F02_ARTIFACTS=DIR KOALA_R05B1MAC_TRANSFER_AGENT=PATH
#   [KOALA_R05B1MAC_HELPER=PATH] scripts/test-r05b1-mac.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
LABEL="${KOALA_R05B1MAC_LABEL:-}"
[[ "$LABEL" =~ ^[a-z0-9-]+$ ]] || { echo "FAIL KOALA_R05B1MAC_LABEL names the kernel under test (kata, ours)"; echo "RESULT: FAIL (0/1)"; exit 1; }
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r05b1mac/evidence/$STAMP-$LABEL"
BUILD="${KOALA_R05B1MAC_BUILD:-$ROOT/.artifacts/r05b1mac/build}"
RUN="/private/tmp/koala-r05b1mac-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/r05b1mac/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/r05b1mac/swiftpm-module-cache"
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

for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/r05b1mac/go-cache" GOMODCACHE="$ROOT/.artifacts/r05b1mac/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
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
# (KOALA_R05B1MAC_HELPER), so the run doesn't need Docker: Docker Desktop's VM
# can put the Mac under memory pressure, which closes VM admission.
if [[ -n "${KOALA_R05B1MAC_HELPER:-}" ]]; then
  cp "$KOALA_R05B1MAC_HELPER" "$RUN/helper"
else
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag koala-r05b1mac-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
  docker rm -f "koala-r05b1mac-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-r05b1mac-${TOKEN:0:8}" koala-r05b1mac-guest-builder >/dev/null
  docker cp "koala-r05b1mac-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
  docker rm -f "koala-r05b1mac-${TOKEN:0:8}" >/dev/null

fi
shasum -a 256 "$RUN/helper" >"$EVIDENCE/helper.sha256"

SOCK="$RUN/sock/manager.sock"
AGENT="${KOALA_R05B1MAC_TRANSFER_AGENT:-}"  # the guest's koala-transfer (a runtime build's guest-tools)
[[ -x "$AGENT" ]] || { echo "FAIL KOALA_R05B1MAC_TRANSFER_AGENT is not the guest's koala-transfer"; echo "RESULT: FAIL (0/1)"; exit 1; }
mkdir -p "$RUN/agents"; cp "$AGENT" "$RUN/agents/koala-transfer"; shasum -a 256 "$AGENT" >"$EVIDENCE/transfer-agent.sha256"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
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

echo "$LABEL" >"$EVIDENCE/label.txt"
echo "${KOALA_R05B1MAC_EXPECT_KOALA_INIT:-}" >"$EVIDENCE/expect-koala-init.txt"  # MAC09: yes|no
shasum -a 256 "$F02/vmlinux.container" >"$EVIDENCE/lean-kernel.sha256"
file -b "$F02/vmlinux.container" >"$EVIDENCE/lean-kernel.file"
"$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
MANAGER_PID=$!
for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && break; sleep 0.5; done
IMAGE="$REGISTRY/tools/busybox:v1"
K() { HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" </dev/null; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
result() { echo "$1 $2" >>"$EVIDENCE/results.txt"; }
kernel_time() {  # the last boot's "Freeing unused kernel" line (PRINTK_TIME)
  K logs lean --serial 2>/dev/null | tr -d '\r' | grep -a 'Freeing unused kernel' | tail -n 1 \
    | sed -E 's/^\[ *([0-9.]+)\].*/\1/'
}
set +e
K create lean --image "$IMAGE" --mode environment --profile lean --cpus 1 --memory 256 --disk 1024 \
  --wait --timeout 120 >"$EVIDENCE/cli/create.out" 2>&1; result create $?

# 1. A warm-up start, then 20 timed starts with the kernel's boot time.
K start lean --wait --timeout 300 >"$EVIDENCE/cli/warm-start.out" 2>&1; result warm-start $?
K logs lean --serial >"$EVIDENCE/console-first-boot.txt" 2>&1
K stop lean --wait --timeout 120 >/dev/null 2>&1
for n in $(seq -w 1 20); do
  t0=$(now_ms); K start lean --wait --timeout 300 >"$EVIDENCE/cli/start-$n.out" 2>&1; code=$?; t1=$(now_ms)
  # The console's boot line is read a second later: read at once, it was
  # sometimes not yet in the log after a fast start (MAC08's second run).
  sleep 1
  printf 'start\t%s\t%s\t%s\t%s\n' "$n" "$((t1 - t0))" "$code" "$(kernel_time)" >>"$EVIDENCE/starts.tsv"
  K stop lean --wait --timeout 120 >/dev/null 2>&1
  sleep 1
done

# 2. Guest memory: three boots, at 30, 60 and 120 s.
for boot in 1 2 3; do
  K start lean --wait --timeout 300 >/dev/null 2>&1
  start=$(date +%s)
  for at in 30 60 120; do
    while [ $(( $(date +%s) - start )) -lt "$at" ]; do sleep 1; done
    K exec lean -- /bin/busybox cat /proc/meminfo 2>/dev/null \
      | sed "s/^/boot$boot at$at /" >>"$EVIDENCE/meminfo.txt"
  done
  # 3. Readahead, devices and CPU features, once.
  if [ "$boot" = 1 ]; then
    K exec lean -- /bin/busybox cat /proc/cmdline >"$EVIDENCE/lean-cmdline.txt" 2>&1
    K exec lean -- /bin/sh -c 'for b in /sys/block/vd*; do echo "$b read_ahead_kb=$(/bin/busybox cat $b/queue/read_ahead_kb) max_sectors_kb=$(/bin/busybox cat $b/queue/max_sectors_kb)"; done; /bin/busybox grep -m1 -i "^Features" /proc/cpuinfo; /bin/busybox uname -r; /bin/busybox cat /sys/devices/system/cpu/vulnerabilities/* 2>/dev/null | /bin/busybox sort | /bin/busybox uniq -c' \
      >"$EVIDENCE/guest-info.txt" 2>&1
    for v in $(K exec lean -- /bin/busybox ls /sys/devices/system/cpu/vulnerabilities 2>/dev/null); do
      echo "$v: $(K exec lean -- /bin/busybox cat /sys/devices/system/cpu/vulnerabilities/$v 2>/dev/null)"
    done >"$EVIDENCE/vulnerabilities.txt"
  fi
  K stop lean --wait --timeout 120 >/dev/null 2>&1
done

# 4. Functional, as L18: exec, DNS, a TCP fetch, 4 MiB copied in and out.
K start lean --wait --timeout 300 >/dev/null 2>&1; result func.start $?
K exec lean -- /bin/sh -c true >/dev/null 2>&1; result func.exec $?
K exec lean -- /bin/sh -c 'nslookup -timeout=2 -retry=1 example.com' >"$EVIDENCE/func-dns.txt" 2>&1; result func.dns $?
K exec lean -- /bin/sh -c 'wget -q -T 10 -O /dev/null http://example.com/' >"$EVIDENCE/func-tcp.txt" 2>&1; result func.tcp $?
head -c 4194304 /dev/urandom >"$RUN/blob.in"
K cp --transfer-helper "$RUN/koala-transfer" "$RUN/blob.in" lean:/tmp/blob >"$EVIDENCE/func-cp-in.txt" 2>&1; result func.cp-in $?
sum=$(K exec lean -- /bin/busybox sha256sum /tmp/blob 2>/dev/null | cut -d' ' -f1)
[ "$sum" = "$(shasum -a 256 "$RUN/blob.in" | cut -d' ' -f1)" ]; result func.cp-guest-sum $?
K cp --transfer-helper "$RUN/koala-transfer" lean:/tmp/blob "$RUN/blob.out" >"$EVIDENCE/func-cp-out.txt" 2>&1; result func.cp-out $?
cmp -s "$RUN/blob.in" "$RUN/blob.out"; result func.cp-same $?
K stop lean --wait --timeout 120 >/dev/null 2>&1
K rm lean >/dev/null 2>&1; result rm $?

# 5. MAC09 (KOALA_R05B1MAC_FULL=1): a full VM, as L18's funcfull: five (or
#    KOALA_R05B1MAC_FULL_STARTS) timed
#    starts, its boot disks' readahead, systemd's state, a container run.
if [ "${KOALA_R05B1MAC_FULL:-}" = 1 ]; then
  K create full --catalog fixture-full --mode environment --wait --timeout 300 >"$EVIDENCE/cli/create-full.out" 2>&1; result full.create $?
  K start full --wait --timeout 600 >"$EVIDENCE/cli/full-warm-start.out" 2>&1; result full.warm-start $?
  K stop full --wait --timeout 300 >/dev/null 2>&1
  FULL_STARTS="${KOALA_R05B1MAC_FULL_STARTS:-5}"  # MAC11: ten for the kernel comparison
  echo "$FULL_STARTS" >"$EVIDENCE/full-expected.txt"
  for n in $(seq 1 "$FULL_STARTS"); do
    t0=$(now_ms); K start full --wait --timeout 600 >"$EVIDENCE/cli/full-start-$n.out" 2>&1; code=$?; t1=$(now_ms)
    printf 'full\t%s\t%s\t%s\n' "$n" "$((t1 - t0))" "$code" >>"$EVIDENCE/full-starts.tsv"
    if [ "$n" = "$FULL_STARTS" ]; then
      K exec full -- /bin/sh -c 'for b in /sys/block/vd*; do echo "$b read_ahead_kb=$(cat $b/queue/read_ahead_kb)"; done; tr " " "\n" </proc/cmdline | grep -E "^(init=|--$|/sbin/)"; free -m | sed -n 2p; grep -E "^(Cached|MemAvailable):" /proc/meminfo' \
        >"$EVIDENCE/full-info.txt" 2>&1
      K exec full -- systemctl is-system-running >"$EVIDENCE/full-system-state.txt" 2>&1
      K cp --transfer-helper "$RUN/koala-transfer" "$TOOLS/busybox" full:/tmp/busybox >/dev/null 2>&1
      K exec full -- /bin/sh -c 'cd /tmp && chmod 755 busybox && tar -c busybox | docker import - mac09/bb >/dev/null && docker run --rm --network none mac09/bb /busybox true' \
        >"$EVIDENCE/full-docker.txt" 2>&1; result full.docker $?
    fi
    sleep 1
    K stop full --wait --timeout 300 >/dev/null 2>&1
    sleep 1
  done
  K rm full >/dev/null 2>&1; result full.rm $?
fi
set -e

kill "$MANAGER_PID" >/dev/null 2>&1 || true; MANAGER_PID=""
sleep 2
pgrep -fl -- "${RUN#/private}/rt/" >"$EVIDENCE/strays-after.txt" || true
sw_vers >"$EVIDENCE/sw-vers.txt"; git -C "$ROOT" rev-parse HEAD >"$EVIDENCE/commit.txt"
python3 "$SCRIPT_DIR/validate_r05b1_mac.py" "$EVIDENCE" | tee "$EVIDENCE/validate.txt"
