#!/bin/bash
# L05C: boot a Linux runtime build (scripts/build-runtime-linux.sh) on this
# host's KVM with L02's harnesses, using the build's own files:
#   lean   lean/vmlinux.container, lean/init.ext4 and lean/base.ext4 as the
#          root (LeanHarness: exec, stdio, stop, balloon, shares)
#   full   full/vmlinux-x86_64, lean/init.ext4, full/root-8192.ext4 and
#          lean/base.ext4 as the control root (FullHarness: systemd, Docker
#          pull, run and build)
# Cloud Hypervisor and virtiofsd are L02's pinned builds (Experiments/L02/.work,
# from fetch-cloud-hypervisor.sh and build-virtiofsd.sh), checked by digest.
# Experiment harnesses, not Koala's worker (L07): evidence that the built
# files boot and behave, not that Koala runs them.
#
#   test-l05c-boot.sh RUNTIME_BUILD
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
L02="$ROOT/Experiments/L02"
BUILD="$(CDPATH= cd -- "${1:?usage: test-l05c-boot.sh RUNTIME_BUILD}" && pwd)"
CH_SHA="829af01ff075bb96c4f183905134c453a88d68cbabdc6b87df21098842581ee9"         # v52.0, fetch-cloud-hypervisor.sh
VIRTIOFSD_SHA="57e4d45e35ab9d4849e8446643aced37093a996576b9a14b69f2cd73bf22a150"  # v1.13.3, L02C1
WORK="$ROOT/.artifacts/l05c/boot-$(date -u +%Y%m%dT%H%M%SZ)"

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit $?; }

echo "work: $WORK"
mkdir -p "$WORK/kernel" "$WORK/initfs" "$WORK/full" "$WORK/home/l05c" "$WORK/bin" "$WORK/virtiofsd"
cp "$BUILD/lean/vmlinux.container" "$WORK/kernel/vmlinuz-x86_64"
cp "$BUILD/lean/init.ext4" "$WORK/initfs/initfs.ext4"
cp --sparse=always "$BUILD/full/root-8192.ext4" "$WORK/full/root-8192.ext4"
cp --sparse=always "$BUILD/lean/base.ext4" "$WORK/home/l05c/rootfs.ext4"
cp "$L02/.work/bin/cloud-hypervisor" "$WORK/bin/cloud-hypervisor"
cp "$L02/.work/virtiofsd/virtiofsd" "$WORK/virtiofsd/virtiofsd"
[ "$(sha256sum <"$WORK/bin/cloud-hypervisor" | cut -d' ' -f1)" = "$CH_SHA" ] \
  && check "cloud-hypervisor is the pinned v52.0" ok || { check "cloud-hypervisor digest" no; finish; }
[ "$(sha256sum <"$WORK/virtiofsd/virtiofsd" | cut -d' ' -f1)" = "$VIRTIOFSD_SHA" ] \
  && check "virtiofsd is the pinned v1.13.3" ok || { check "virtiofsd digest" no; finish; }
[ "$(cmp -s "$BUILD/lean/vmlinux.container" "$BUILD/full/vmlinux-x86_64" && echo same)" = same ] \
  && check "the lean and full kernels are the same file" ok || check "lean and full kernels" no
chmod -R a+rX "$WORK"; chmod a+rwx "$WORK" "$WORK/home"

for smoke in lean full; do
  echo "== $smoke"
  L02_WORK="$WORK" "$L02/$smoke-smoke.sh" | tee "$WORK/$smoke-smoke.txt"
  [ "${PIPESTATUS[0]}" -eq 0 ] && check "the $smoke profile boots and passes L02's $smoke checks" ok \
    || check "the $smoke profile" no "see $WORK/$smoke-smoke.txt"
done
finish
