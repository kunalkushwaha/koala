#!/bin/bash
# L02A (ADR 0006): builds vminitd and vmexec for x86_64-swift-linux-musl with
# containerization 0.47.0's own pins (Swift 6.3.0, the 6.3 static Linux SDK by
# checksum) and packs them into initfs.ext4 with upstream's build-initfs.sh.
# Prints one PASS/FAIL line per check and a RESULT line.
set -euo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}/initfs"
VOLUME="${L02_SOURCES_VOLUME:-koala-linux-build}"
BUILDER="swift@sha256:9949aac363e63fe96c44d08e3d00878fecbad7f50cb5450067c702012d6990e4"  # 6.3.0-noble
SDK_URL="https://download.swift.org/swift-6.3-release/static-sdk/swift-6.3-RELEASE/swift-6.3-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz"
SDK_SHA="d2078b69bdeb5c31202c10e9d8a11d6f66f82938b51a4b75f032ccb35c4c286c"   # vminitd/Makefile
MAKEFILE_SHA="ad7a789157a22d7d0cc9a833e939e5c447c9d4d974c5fd34fb9193520931f1a9"  # vminitd/Makefile, 0.47.0
INITFS_SCRIPT_SHA="63f916780e9b67e9a498828369cf367adc1e6383cfbbc6fc8a06eebec029055e"  # scripts/build-initfs.sh

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
digest() { sha256sum "$1" | awk '{print $1}'; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; }

mkdir -p "$WORK"
docker run --rm -v "$VOLUME":/sources:ro -v "$WORK":/out "$BUILDER" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq e2fsprogs make curl ca-certificates file >/dev/null
  cp -a /sources/checkouts/containerization /tmp/containerization
  cd /tmp/containerization
  sha256sum vminitd/Makefile scripts/build-initfs.sh > /out/inputs.sha256
  curl -fsSL -o /tmp/sdk.tar.gz "'"$SDK_URL"'"
  swift sdk install /tmp/sdk.tar.gz --checksum "'"$SDK_SHA"'" > /out/sdk-install.log 2>&1
  # L05C: a fixed build time (vminitd embeds it), as the kernel recipe has. Two
  # builds then differ only in .swift_modhash and the build ID (validate_r01a.py).
  make -C vminitd LIBC=musl BUILD_CONFIGURATION=release BUILD_TIME=2026-01-01T00:00:00Z > /out/vminitd-build.log 2>&1
  ./scripts/build-initfs.sh --vminitd vminitd/bin/vminitd --vmexec vminitd/bin/vmexec --ext4 /out/initfs.ext4 > /out/initfs.log 2>&1
  cp vminitd/bin/vminitd vminitd/bin/vmexec /out/
  file /out/vminitd > /out/vminitd.file 2>/dev/null || true
' && check "vminitd build and initfs pack" ok || { check "vminitd build and initfs pack" no "see $WORK/*.log"; finish; }

grep -q "^$MAKEFILE_SHA  vminitd/Makefile$" "$WORK/inputs.sha256" && check "vminitd/Makefile sha256" ok || check "vminitd/Makefile sha256" no
grep -q "^$INITFS_SCRIPT_SHA  scripts/build-initfs.sh$" "$WORK/inputs.sha256" && check "build-initfs.sh sha256" ok || check "build-initfs.sh sha256" no
[ -s "$WORK/initfs.ext4" ] && check "initfs.ext4 produced" ok || check "initfs.ext4 produced" no
# vminitd must be a static x86_64 ELF to run as PID 1 in the guest.
head -c 20 "$WORK/vminitd" | od -An -tx1 | tr -d ' \n' | grep -q '^7f454c46020101' && check "vminitd is a 64-bit ELF" ok || check "vminitd is a 64-bit ELF" no
[ "$(od -An -tu2 -j18 -N2 "$WORK/vminitd" | tr -d ' ')" = 62 ] && check "vminitd machine is x86_64" ok || check "vminitd machine is x86_64" no
for file in vminitd vmexec initfs.ext4; do echo "$file sha256 $(digest "$WORK/$file")"; done
finish
