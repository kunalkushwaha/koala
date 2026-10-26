#!/bin/bash
# L07D: the Cloud Hypervisor backend on this host's KVM, with a Linux runtime
# build's own files. In the pinned Swift image, as a user in the kvm group:
#   aLeanVMBootsExecsAndDrainsOnCloudHypervisor       the backend, lean
#   aFullVMBootsSystemdAndPowersOffOnCloudHypervisor   the backend, full
#   aConfinedWorkerBootsALeanVM                        the real worker, confined, with a
#                                                      koala-net session through its vhost-user device
#   unixConnectsAreSupervisedToTheProfilesDirectories  koala-confine's supervision
#   sigtermToTheSupervisorReachesTheProgramWhenTheLauncherBlockedIt   its signals
#   aKilledWorkerLeavesNoHypervisorBehind              recovery reaps the run (L07G1)
#   aKilledHypervisorStopsTheVM                        the instance follows CH's exit (L07G4)
#     (a container's default seccomp refuses pidfd_getfd, so check-linux skips both)
# The files: RUNTIME_BUILD's kernel, init, Alpine base, writable template and
# full root; the lean control filesystem from RELEASE's lean bundle; L02's
# pinned cloud-hypervisor (v52.0) and virtiofsd (v1.13.3), checked by digest.
# Build the tests first (scripts/check-linux.sh). Prints one PASS or FAIL line
# per check and a RESULT line. KOALA_L07D_LEARN=1 instead runs only the
# confined worker's boot with every syscall allowed, under strace, and leaves
# the trace in the evidence directory (scripts/learn-worker-syscalls.sh).
#
#   test-l07d.sh RUNTIME_BUILD RELEASE
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BUILD="$(CDPATH= cd -- "${1:?usage: test-l07d.sh RUNTIME_BUILD RELEASE}" && pwd)"
RELEASE="$(CDPATH= cd -- "${2:?usage: test-l07d.sh RUNTIME_BUILD RELEASE}" && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
CH_SHA="829af01ff075bb96c4f183905134c453a88d68cbabdc6b87df21098842581ee9"
VIRTIOFSD_SHA="57e4d45e35ab9d4849e8446643aced37093a996576b9a14b69f2cd73bf22a150"
TOOLS="$ROOT/Experiments/L02/.work"
EVIDENCE="$ROOT/.artifacts/l07d/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVIDENCE"; echo "evidence: $EVIDENCE"
[ "$(sha256sum <"$TOOLS/bin/cloud-hypervisor" | cut -d' ' -f1)" = "$CH_SHA" ] || { echo "FAIL cloud-hypervisor digest"; exit 1; }
[ "$(sha256sum <"$TOOLS/virtiofsd/virtiofsd" | cut -d' ' -f1)" = "$VIRTIOFSD_SHA" ] || { echo "FAIL virtiofsd digest"; exit 1; }
LEAN=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["runtimes"]["lean"]["digest"][7:])' "$RELEASE/release.json")
CONTROL=$(python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); print(next(a["sha256"] for a in m["artifacts"] if a["role"]=="base-filesystem"))' "$RELEASE/bundles/sha256/$LEAN/manifest.json")
# Docker's own seccomp profile is off, so the hypervisors meet the kernel as
# on a host (it refuses process_vm_readv, which koala-confine's supervisor
# uses); Koala's confinement inside is what the tests check.
docker run --rm --device /dev/kvm --security-opt seccomp=unconfined -e KVM_GID="$(stat -c %g /dev/kvm)" -e OWNER="$(id -u):$(id -g)" \
  -e LEARN="${KOALA_L07D_LEARN:-}" \
  -v "$ROOT":/src -v koala-linux-build:/build -v "$BUILD":/rb:ro -v "$RELEASE":/rel:ro -v "$TOOLS":/tools:ro \
  -v "$EVIDENCE":/out "$IMAGE" bash -c '
  apt-get update -qq >/dev/null && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev \
    libssl-dev zlib1g-dev libsecret-1-0 strace >/dev/null 2>&1
  D=/tmp/l07d; mkdir -p $D/tools
  cp /rb/lean/vmlinux.container $D/kernel; cp /rb/lean/init.ext4 $D/init.ext4
  cp --sparse=always /rb/lean/base.ext4 $D/alpine.ext4; cp --sparse=always /rb/lean/writable.ext4 $D/writable.ext4
  cp --sparse=always /rb/full/root-8192.ext4 $D/full-root.ext4
  cp --sparse=always /rel/bundles/sha256/'"$LEAN"'/blobs/sha256/'"$CONTROL"' $D/control.ext4
  cp /tools/bin/cloud-hypervisor /tools/virtiofsd/virtiofsd $D/tools/
  # L07F2: koala-net as check-linux built it: one copy runs the session, the
  # other the VM'"'"'s device (so a learning trace tells them apart).
  cp /build/koala-net $D/tools/koala-net-session; cp /build/koala-net $D/tools/koala-net
  U=$(getent passwd 1000 | cut -d: -f1)
  groupadd -g "$KVM_GID" kvmhost 2>/dev/null; usermod -aG "$(getent group "$KVM_GID" | cut -d: -f1)" "$U"
  chown -R "$U" $D; chmod 700 $D; chmod 600 $D/*.ext4 $D/kernel; chmod 755 $D/tools $D/tools/*
  # check-linux leaves the build world-writable for its test user; the plan
  # refuses a hypervisor tool others can write, koala-confine included.
  chmod 755 "$(readlink -f /build/debug/koala-confine)"
  if [ -n "$LEARN" ]; then
    chmod 777 /out
    su "$U" -s /bin/bash -c "umask 022 && cd /src && HOME=/tmp TMPDIR=/build/tmp KOALA_L07D_DIR=$D KOALA_L07C_LEARN_SYSCALLS=1 \
      KOALA_NET_HELPER=$D/tools/koala-net-session KOALA_NET_DEVICE=$D/tools/koala-net \
      strace -f -qq -o /out/trace swift test --skip-build --no-parallel --build-path /build \
        --filter aConfinedWorkerBootsALeanVM" > /out/test.log 2>&1
  else
    su "$U" -s /bin/bash -c "umask 022 && cd /src && HOME=/tmp TMPDIR=/build/tmp KOALA_L07D_DIR=$D \
      KOALA_NET_HELPER=$D/tools/koala-net-session KOALA_NET_DEVICE=$D/tools/koala-net \
      swift test --skip-build --no-parallel --build-path /build \
        --filter \"aLeanVMBootsExecsAndDrainsOnCloudHypervisor|aFullVMBootsSystemdAndPowersOffOnCloudHypervisor|aConfinedWorkerBootsALeanVM|unixConnectsAreSupervisedToTheProfilesDirectories|sigtermToTheSupervisorReachesTheProgramWhenTheLauncherBlockedIt|aKilledWorkerLeavesNoHypervisorBehind|aKilledHypervisorStopsTheVM\"" \
      > /out/test.log 2>&1
  fi
  chown -R "$OWNER" /out'
grep -E "^(✔|✘|➜) Test (a|the|unix|sigterm)" "$EVIDENCE/test.log" | sed "s/ after .*//"
if [ -n "${KOALA_L07D_LEARN:-}" ]; then
  grep -q "✔ Test aConfinedWorkerBootsALeanVM() passed" "$EVIDENCE/test.log" && echo "learning run passed: $EVIDENCE/trace" \
    || { echo "learning run failed: $EVIDENCE/test.log"; exit 1; }
  exit 0
fi
passed=0; failed=0
for test in aLeanVMBootsExecsAndDrainsOnCloudHypervisor aFullVMBootsSystemdAndPowersOffOnCloudHypervisor aConfinedWorkerBootsALeanVM \
            unixConnectsAreSupervisedToTheProfilesDirectories sigtermToTheSupervisorReachesTheProgramWhenTheLauncherBlockedIt \
            aKilledWorkerLeavesNoHypervisorBehind aKilledHypervisorStopsTheVM; do
  if grep -q "✔ Test $test() passed" "$EVIDENCE/test.log"; then echo "PASS $test"; passed=$((passed+1))
  else echo "FAIL $test"; failed=$((failed+1)); fi
done
echo "RESULT $passed passed, $failed failed"
[ "$failed" = 0 ]
