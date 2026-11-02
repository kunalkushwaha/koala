#!/bin/bash
# L18 (#308): experimental guest kernels for the lean profile, built apart
# from main's recipe (Experiments/L02/build-kernel.sh is not changed). Both
# from the same pinned Linux 6.18.5 source, as uncompressed ELF vmlinux,
# which Cloud Hypervisor boots through PVH without decompressing:
#
#   k1  main's config (containerization's config-x86_64 + Koala's fragment,
#       config.built) with CONFIG_PVH=y: the same kernel, only not compressed.
#   e2  Kata's way: allnoconfig + Kata 3.17.0's common and x86_64 fragments
#       (those not tagged !x86_64), less pmem/DAX, memory hotplug and debug, + Koala's
#       fragment (Experiments/L02/kernel-x86_64.fragment).
#
# Prints one PASS or FAIL line per check and a RESULT line; the options a
# fragment asked for that the final config lacks are listed in
# OUT/missing-VARIANT.txt.
#
#   l18-build-kernel.sh k1|e2 KATA_SOURCE OUT
set -euo pipefail
VARIANT=$1 KATA="$(CDPATH= cd -- "$2" && pwd)" OUT=$3
HERE="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK="$HERE/Experiments/L02/.work/kernel"
BUILDER="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # as L02
# L18_SOURCE / L18_SOURCE_SHA: another kernel source (for example Kata's
# 6.12.28, to tell the kernel's version from the recipe); 6.18.5 by default.
SOURCE="${L18_SOURCE:-$WORK/source.tar.xz}"
SOURCE_SHA="${L18_SOURCE_SHA:-189d1f409cef8d0d234210e04595172df392f8cb297e14b447ed95720e2fd940}"
mkdir -p "$OUT"; OUT="$(CDPATH= cd -- "$OUT" && pwd)"
pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; }

[ "$(sha256sum <"$SOURCE" | cut -d' ' -f1)" = "$SOURCE_SHA" ] && check "kernel source sha256 ($(basename "$(dirname "$SOURCE")")/$(basename "$SOURCE"))" ok \
  || { check "kernel source sha256" no; finish; }

docker run --rm -e VARIANT="$VARIANT" -v "$SOURCE":/source.tar.xz:ro -v "$WORK":/work:ro -v "$KATA":/kata:ro -v "$HERE/Experiments/L02":/l02:ro \
  -v "$OUT":/out "$BUILDER" bash -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq build-essential flex bison bc libelf-dev libssl-dev xz-utils >/dev/null
  export KBUILD_BUILD_TIMESTAMP="2026-01-01 00:00:00 UTC" KBUILD_BUILD_USER=koala KBUILD_BUILD_HOST=koala LOCALVERSION=""
  # As Kata: the architecture is explicit. Without it allnoconfig on this
  # host gives a 32-bit (i386) kernel (found by E2'"'"'s first build).
  export ARCH=x86_64
  mkdir -p /k && tar -xf /source.tar.xz -C /k --strip-components=1
  cd /k
  F=/kata/tools/packaging/kernel/configs/fragments
  if [ "$VARIANT" = k1 ]; then
    cp /work/config.built .config
    printf "CONFIG_PVH=y\n" > /tmp/pvh.conf
    scripts/kconfig/merge_config.sh -m .config /tmp/pvh.conf > /out/merge-k1.log 2>&1
    FRAGS="/tmp/pvh.conf"
  else
    # Hotplug: PCI and CPU kept (Cloud Hypervisor adds devices to a running
    # guest); only memory hotplug left out (#308). Without PCI hotplug the
    # first 64-bit E2 booted but never became ready.
    grep -h -v -e "^CONFIG_MEMORY_HOTPLUG" $F/common/hotplug.conf $F/x86_64/hotplug.conf > /tmp/hotplug-pci.conf
    COMMON=$(grep -L -e "!x86_64" $F/common/*.conf | grep -v -e /dax.conf -e /pmem.conf -e /hotplug.conf -e /debug.conf)
    ARCH_FRAGS=$(ls $F/x86_64/*.conf | grep -v -e /hotplug.conf)
    FRAGS="$COMMON $ARCH_FRAGS /tmp/hotplug-pci.conf /l02/kernel-x86_64.fragment"
    echo "$FRAGS" | tr " " "\n" > /out/fragments-e2.txt
    # As Kata (merge_config.sh -n): unset options are "no" (allnoconfig), not
    # their defaults; the first fragment is the base.
    scripts/kconfig/merge_config.sh -n $FRAGS > /out/merge-e2.log 2>&1
  fi
  make olddefconfig >/dev/null
  # What a fragment asked for and the final config lacks.
  for f in $FRAGS; do
    grep -hE "^CONFIG_[A-Z0-9_]+=[ym]" "$f" | while IFS== read -r k v; do
      grep -qx "$k=$v" .config || grep -qx "$k=y" .config || echo "$k=$v ($(basename $f))"
    done
  done | sort -u > /out/missing-$VARIANT.txt
  make -j"$(nproc)" vmlinux > /out/build-$VARIANT.log 2>&1
  cp vmlinux /out/vmlinux-$VARIANT && cp .config /out/config-$VARIANT
  chown -R '"$(id -u):$(id -g)"' /out
' && check "the $VARIANT kernel builds" ok || { check "the $VARIANT kernel builds" no "see $OUT/build-$VARIANT.log"; finish; }

file "$OUT/vmlinux-$VARIANT" | grep -q "ELF 64-bit.*x86-64" && check "$VARIANT: a 64-bit x86-64 ELF" ok \
  || check "$VARIANT: a 64-bit x86-64 ELF" no "$(file -b "$OUT/vmlinux-$VARIANT" | cut -c1-60)"
grep -q "^CONFIG_PVH=y" "$OUT/config-$VARIANT" && check "$VARIANT: CONFIG_PVH (Cloud Hypervisor boots the ELF)" ok \
  || check "$VARIANT: CONFIG_PVH (Cloud Hypervisor boots the ELF)" no
echo "NOTE $VARIANT: $(stat -c %s "$OUT/vmlinux-$VARIANT") bytes, $(grep -c "=y$" "$OUT/config-$VARIANT") options =y, $(wc -l <"$OUT/missing-$VARIANT.txt") requested options missing"
finish
