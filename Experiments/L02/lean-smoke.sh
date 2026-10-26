#!/bin/bash
# L02B (ADR 0006): builds LeanHarness in the pinned Swift 6.3.3 image and runs
# it on this host's KVM as UID 1000 (kvm group only), with L02A's kernel,
# initfs and Cloud Hypervisor and a fresh copy of the alpine:3.20 (amd64)
# root file system. Containerization is 0.47.0 with the L02B1 fixes (fork,
# exact revision). Prints PASS/FAIL lines and a RESULT line.
set -uo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
RUNNER="koala-l02-runner:1"   # built by boot-smoke.sh
KVM_GID="$(stat -c %g /dev/kvm)"

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }

mkdir -p "$WORK/lean"
docker volume create koala-l02b-build >/dev/null
docker run --rm -v "$HERE/LeanHarness":/src:ro -v koala-l02b-build:/build -v "$WORK/lean":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null
  mkdir -p /tmp/h && cp -a /src/. /tmp/h && cd /tmp/h
  swift build -c release --build-path /build > /out/build.log 2>&1
  cp /build/release/LeanHarness /out/LeanHarness
' && check "LeanHarness build" ok || { check "LeanHarness build" no "see $WORK/lean/build.log"; echo "RESULT $pass passed, $fail failed"; exit 1; }

# The harness pins containerization 0.47.0 plus the two L02B1 fixes; record
# the revision that was actually resolved.
docker run --rm -v koala-l02b-build:/build:ro "$IMAGE" bash -c \
  'git -C /build/checkouts/containerization rev-parse HEAD 2>/dev/null || echo unknown' | sed 's/^/NOTE containerization revision /'

ROOTFS="$(find "$WORK/home" -name rootfs.ext4 | head -1)"
[ -n "$ROOTFS" ] || { check "alpine root file system from L02A" no "run boot-smoke.sh first"; echo "RESULT $pass passed, $fail failed"; exit 1; }
cp --sparse=always "$ROOTFS" "$WORK/lean/rootfs.ext4"
rm -rf "$WORK/lean/runtime"

# virtiofsd: L02C1's pinned build. Docker's seccomp profile blocks its namespace
# sandbox, so it runs with --sandbox none here (virtiofsd-sandbox-probe.sh
# records what the host itself allows).
[ -x "$WORK/virtiofsd/virtiofsd" ] || { check "virtiofsd from build-virtiofsd.sh" no "run build-virtiofsd.sh first"; echo "RESULT $pass passed, $fail failed"; exit 1; }
rm -rf "$WORK/lean/shares"
docker run --rm --device /dev/kvm -e L02B_DRAIN_ROUNDS="${L02B_DRAIN_ROUNDS:-5}" -e CONTAINERIZATION_NO_VIRTIOFSD_SANDBOX=1 -v "$WORK":/work "$RUNNER" \
  setpriv --reuid 1000 --regid 1000 --groups "$KVM_GID" -- \
  /work/lean/LeanHarness --kernel /work/kernel/vmlinuz-x86_64 --initfs /work/initfs/initfs.ext4 \
    --rootfs /work/lean/rootfs.ext4 --ch /work/bin/cloud-hypervisor --virtiofsd /work/virtiofsd/virtiofsd --runtime-root /work/lean/runtime \
  2> "$WORK/lean/harness.stderr" | tee "$WORK/lean/harness.out"
harness=${PIPESTATUS[0]}
[ "$harness" -eq 0 ] && check "LeanHarness checks" ok || check "LeanHarness checks" no "exit $harness, see $WORK/lean/harness.stderr"
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
