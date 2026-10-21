#!/bin/bash
# L03A (ADR 0006 option A): guest networking through koala-net over vhost-user,
# with no privilege. Builds koala-net-vhost (pinned Go image) and NetHarness
# (pinned Swift image), then runs the harness in a container that has only
# /dev/kvm: no NET_ADMIN, no /dev/net/tun, no root setup step. Inside, every
# process (the host echo fixture, koala-net-vhost, Cloud Hypervisor, the
# harness) runs as UID 1000 with no capabilities. Prints PASS/FAIL lines and a
# RESULT line.
set -uo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$HERE/../.." && pwd)"
WORK="${L02_WORK:-$HERE/.work}"
OUT="$WORK/net"
SWIFT="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
GO="golang@sha256:47ce5636e9936b2c5cbf708925578ef386b4f8872aec74a67bd13a627d242b19"   # 1.26.2-bookworm
RUNNER="koala-l02-runner:1"   # built by boot-smoke.sh
NETRUNNER="koala-l03a-runner:1"
KVM_GID="$(stat -c %g /dev/kvm)"

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit $?; }

ALPINE="$(find "$WORK/home" -name rootfs.ext4 | head -1)"
[ -n "$ALPINE" ] || { check "L02A alpine root" no "run boot-smoke.sh first"; finish; }
rm -rf "$OUT"; mkdir -p "$OUT/events"

docker volume create koala-go-cache >/dev/null
docker run --rm -v "$ROOT/NetworkHelper":/src:ro -v koala-go-cache:/go -v "$OUT":/out "$GO" bash -c '
  cp -a /src /tmp/nh && cd /tmp/nh && CGO_ENABLED=0 GOFLAGS=-mod=readonly go build -o /out/koala-net-vhost ./cmd/koala-net-vhost
' > "$OUT/go-build.log" 2>&1 && check "koala-net-vhost build" ok || { check "koala-net-vhost build" no "see $OUT/go-build.log"; finish; }

docker volume create koala-l02b-build >/dev/null
docker run --rm -v "$HERE/LeanHarness":/src:ro -v koala-l02b-build:/build -v "$OUT":/out "$SWIFT" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null
  mkdir -p /tmp/h && cp -a /src/. /tmp/h && cd /tmp/h
  swift build -c release --build-path /build --product NetHarness > /out/build.log 2>&1
  cp /build/release/NetHarness /out/NetHarness
' && check "NetHarness build" ok || { check "NetHarness build" no "see $OUT/build.log"; finish; }

printf 'FROM %s\nRUN apt-get update -qq && apt-get install -y -qq socat >/dev/null\n' "$RUNNER" \
  | docker build -q -t "$NETRUNNER" - >/dev/null && check "runner image (socat for the host echo fixture)" ok || { check "runner image" no; finish; }

cp --sparse=always "$ALPINE" "$OUT/rootfs.ext4"
cp "$HERE/net/policy-allow.json" "$HERE/net/policy-deny.json" "$OUT/"
chmod a+w "$OUT" "$OUT/events" "$OUT/rootfs.ext4"   # UID 1000 in the container writes these

# Only /dev/kvm: no --cap-add, no /dev/net/tun.
docker run --rm --device /dev/kvm -v "$WORK":/work "$NETRUNNER" \
  setpriv --reuid 1000 --regid 1000 --groups "$KVM_GID" --inh-caps=-all --bounding-set=-all --no-new-privs -- bash -c '
  socat TCP-LISTEN:5201,bind=127.0.0.1,reuseaddr,fork EXEC:cat &
  sleep 0.3
  exec /work/net/NetHarness --kernel /work/kernel/vmlinuz-x86_64 --initfs /work/initfs/initfs.ext4 \
    --rootfs /work/net/rootfs.ext4 --ch /work/bin/cloud-hypervisor --runtime-root /work/net/runtime \
    --koala-net /work/net/koala-net-vhost --policy-allow /work/net/policy-allow.json \
    --policy-deny /work/net/policy-deny.json --events-dir /work/net/events
' 2> "$OUT/harness.stderr" | tee "$OUT/harness.out"
harness=${PIPESTATUS[0]}
[ "$harness" -eq 0 ] && check "NetHarness checks" ok || check "NetHarness checks" no "exit $harness, see $OUT/harness.stderr and $OUT/events/"
finish
