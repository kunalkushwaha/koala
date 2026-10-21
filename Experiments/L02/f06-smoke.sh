#!/bin/bash
# L03B (ADR 0006): F06's guest-root network policy suite on Linux, through
# Cloud Hypervisor and koala-net over vhost-user, judged by F06's own validator
# (scripts/validate_f06.py, with --attachment vhost-user/SOCK_DGRAM). Also
# checks that F06Linux's probe block is F06's byte for byte. The container has
# only /dev/kvm; everything in it runs as UID 1000 with no capabilities.
# Prints PASS/FAIL lines and a RESULT line.
set -uo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$HERE/../.." && pwd)"
WORK="${L02_WORK:-$HERE/.work}"
OUT="$WORK/f06"
SWIFT="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
GO="golang@sha256:47ce5636e9936b2c5cbf708925578ef386b4f8872aec74a67bd13a627d242b19"   # 1.26.2-bookworm
NETRUNNER="koala-l03a-runner:1"   # built by net-smoke.sh (socat)
KVM_GID="$(stat -c %g /dev/kvm)"
TCP_PORT=5301 UDP_PORT=5311

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit $?; }

# 1. Parity: the probe block is F06's, byte for byte.
python3 -I - "$ROOT/Experiments/F06/Sources/KoalaF06/main.swift" "$HERE/LeanHarness/Sources/F06Linux/main.swift" <<'PY' \
  && check "F06Linux's probe block equals F06's (lines 121-203) byte for byte" ok || check "probe parity" no
import sys
f06 = open(sys.argv[1]).read().splitlines(keepends=True)[120:203]
lines = open(sys.argv[2]).read().splitlines(keepends=True)
begin = next(i for i, l in enumerate(lines) if "PARITY-BEGIN" in l) + 1
end = next(i for i, l in enumerate(lines) if "PARITY-END" in l)
sys.exit(0 if "".join(f06) == "".join(lines[begin:end]) else 1)
PY

ALPINE="$(find "$WORK/home" -name rootfs.ext4 | head -1)"
[ -n "$ALPINE" ] || { check "L02A alpine root" no "run boot-smoke.sh first"; finish; }
docker image inspect "$NETRUNNER" >/dev/null 2>&1 || { check "runner image" no "run net-smoke.sh first"; finish; }
rm -rf "$OUT"; mkdir -p "$OUT/evidence"

docker run --rm -v "$ROOT/NetworkHelper":/src:ro -v koala-go-cache:/go -v "$OUT":/out "$GO" bash -c '
  cp -a /src /tmp/nh && cd /tmp/nh && CGO_ENABLED=0 GOFLAGS=-mod=readonly go build -o /out/koala-net-vhost ./cmd/koala-net-vhost
' > "$OUT/go-build.log" 2>&1 && check "koala-net-vhost build" ok || { check "koala-net-vhost build" no "see $OUT/go-build.log"; finish; }
docker run --rm -v "$HERE/LeanHarness":/src:ro -v koala-l02b-build:/build -v "$OUT":/out "$SWIFT" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null
  mkdir -p /tmp/h && cp -a /src/. /tmp/h && cd /tmp/h
  swift build -c release --build-path /build --product F06Linux > /out/build.log 2>&1
  cp /build/release/F06Linux /out/F06Linux
' && check "F06Linux build" ok || { check "F06Linux build" no "see $OUT/build.log"; finish; }
cp --sparse=always "$ALPINE" "$OUT/rootfs.ext4"
chmod a+w "$OUT" "$OUT/evidence"

# 2. The suite: F06's TCP and UDP echo fixtures on loopback (socat), then F06Linux.
#    The work directory is mounted at its own path, so the report's evidence
#    paths are true on the host, where the validator reads them.
docker run --rm --device /dev/kvm -v "$WORK":"$WORK" "$NETRUNNER" \
  setpriv --reuid 1000 --regid 1000 --groups "$KVM_GID" --inh-caps=-all --bounding-set=-all --no-new-privs -- bash -c "
  socat TCP-LISTEN:$TCP_PORT,bind=127.0.0.1,reuseaddr,fork EXEC:cat &
  socat UDP4-RECVFROM:$UDP_PORT,bind=127.0.0.1,fork EXEC:cat &
  sleep 0.3
  $WORK/f06/F06Linux --kernel $WORK/kernel/vmlinuz-x86_64 --initfs $WORK/initfs/initfs.ext4 \
    --rootfs $WORK/f06/rootfs.ext4 --ch $WORK/bin/cloud-hypervisor --runtime-root /tmp/koala-f06-runtime \
    --koala-net $WORK/f06/koala-net-vhost --tcp-port $TCP_PORT --udp-port $UDP_PORT --evidence-dir $WORK/f06/evidence
" 2> "$OUT/harness.stderr" | tee "$OUT/harness.out"
[ "${PIPESTATUS[0]}" -eq 0 ] && check "F06 suite on Linux (every probe as F06 expects)" ok || check "F06 suite on Linux" no "see $OUT/harness.out, $OUT/harness.stderr"

# 3. F06's own validator, unchanged except the attachment it expects.
python3 -I "$ROOT/scripts/validate_f06.py" --attachment vhost-user/SOCK_DGRAM "$OUT/evidence" > "$OUT/validation.json" 2>&1 \
  && check "scripts/validate_f06.py passes ($(python3 -c "import json;print(json.load(open('$OUT/validation.json'))['count'])" 2>/dev/null) checks)" ok \
  || check "scripts/validate_f06.py" no "$(tail -1 "$OUT/validation.json")"
finish
