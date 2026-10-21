#!/bin/bash
# L02C3 (ADR 0006): the full (Docker) profile on Cloud Hypervisor. Builds
# FullHarness, copies L02C2's amd64 full root and L02A's alpine control root,
# and runs the harness in a throwaway container whose network namespace holds a
# temporary network (a TAP owned by UID 1000, NAT, a DNS forwarder; created as
# root inside that container only). The harness and the VM run as UID 1000
# with the kvm group and no capabilities. Prints PASS/FAIL lines and a RESULT
# line. The host's own network configuration is never touched.
set -uo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}"
OUT="$WORK/fullvm"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
RUNNER="koala-l02-runner:1"   # built by boot-smoke.sh
NETRUNNER="koala-l02c3-netrunner:1"
KVM_GID="$(stat -c %g /dev/kvm)"

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit $?; }

[ -s "$WORK/full/root-8192.ext4" ] || { check "L02C2 full root" no "run build-full-root.sh first"; finish; }
ALPINE="$(find "$WORK/home" -name rootfs.ext4 | head -1)"
[ -n "$ALPINE" ] || { check "L02A alpine root" no "run boot-smoke.sh first"; finish; }
mkdir -p "$OUT"

docker volume create koala-l02b-build >/dev/null
docker run --rm -v "$HERE/LeanHarness":/src:ro -v koala-l02b-build:/build -v "$OUT":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null
  mkdir -p /tmp/h && cp -a /src/. /tmp/h && cd /tmp/h
  swift build -c release --build-path /build --product FullHarness > /out/build.log 2>&1
  cp /build/release/FullHarness /out/FullHarness
' && check "FullHarness build" ok || { check "FullHarness build" no "see $OUT/build.log"; finish; }

printf 'FROM %s\nRUN apt-get update -qq && apt-get install -y -qq iproute2 nftables dnsmasq-base >/dev/null\n' "$RUNNER" \
  | docker build -q -t "$NETRUNNER" - >/dev/null && check "network runner image" ok || { check "network runner image" no; finish; }

# Fresh disks: the full root (sparse copy), the control root, one writable layer per boot.
rm -rf "$OUT/disks" "$OUT/runtime" "$OUT/boot"; mkdir -p "$OUT/disks/writable" "$OUT/boot"
cp --sparse=always "$WORK/full/root-8192.ext4" "$OUT/disks/full-root.ext4"
cp --sparse=always "$ALPINE" "$OUT/disks/control-root.ext4"
for boot in l02c3-first l02c3-second l02c3-third; do
  truncate -s 128M "$OUT/disks/writable/$boot.ext4"
done
docker run --rm -v "$OUT/disks/writable":/w "$RUNNER" sh -c 'for f in /w/*.ext4; do mkfs.ext4 -q -F "$f"; done; chown -R 1000:1000 /w' \
  && check "disks prepared" ok || { check "disks prepared" no; finish; }
chmod -R u+rwX "$OUT/disks"

docker run --rm --device /dev/kvm --device /dev/net/tun --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 \
  -v "$WORK":/work "$NETRUNNER" bash -c '
  set -e
  # The temporary network, as root, inside this container only.
  ip tuntap add dev kt0 mode tap user 1000 vnet_hdr
  ip addr add 192.168.127.1/24 dev kt0
  ip link set kt0 up
  nft add table ip l02c3
  nft add chain ip l02c3 post "{ type nat hook postrouting priority 100; }"
  nft add rule ip l02c3 post ip saddr 192.168.127.0/24 oifname eth0 masquerade
  dnsmasq --listen-address=192.168.127.1 --bind-dynamic --no-hosts --resolv-file=/etc/resolv.conf \
    --pid-file=/run/dnsmasq.pid --log-facility=/work/fullvm/dnsmasq.log
  echo "  network: $(ip -br addr show kt0 | tr -s " "); upstream $(grep -m1 ^nameserver /etc/resolv.conf)"
  # The harness and the VM: UID 1000, kvm group, no capabilities.
  exec setpriv --reuid 1000 --regid 1000 --groups '"$KVM_GID"' --inh-caps=-all --bounding-set=-all --no-new-privs -- \
    /work/fullvm/FullHarness --kernel /work/kernel/vmlinuz-x86_64 --initfs /work/initfs/initfs.ext4 \
      --full-root /work/fullvm/disks/full-root.ext4 --control-root /work/fullvm/disks/control-root.ext4 \
      --control-writable-dir /work/fullvm/disks/writable --ch /work/bin/cloud-hypervisor \
      --runtime-root /work/fullvm/runtime --tap kt0 --boot-log-dir /work/fullvm/boot
' 2> "$OUT/harness.stderr" | tee "$OUT/harness.out"
harness=${PIPESTATUS[0]}
[ "$harness" -eq 0 ] && check "FullHarness checks" ok || check "FullHarness checks" no "exit $harness, see $OUT/harness.stderr and $OUT/boot/"
finish
