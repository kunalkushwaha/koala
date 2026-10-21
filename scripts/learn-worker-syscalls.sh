#!/bin/bash
# L07C: learns the Linux worker's seccomp allow-list: the real worker
# (`koala-manager worker`) launched by ProductionWorkerRuntime under the rest
# of its per-run confinement with every syscall allowed
# (LinuxWorkerConfinementTests, KOALA_L07C_LEARN_SYSCALLS=1), under
# `strace -f` in the pinned Swift image as a non-root user. Writes the list
# (less getcpu, the canary; plus the Swift runtime's dispatch-thread calls)
# into Sources/KoalaRuntime/WorkerConfinementProfile.swift. Review the diff.
# The run reaches boot, where the worker stops for want of a backend; L07D
# re-learns it with Cloud Hypervisor.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
OUT="$(mktemp -d)"; chmod 777 "$OUT"
trap 'echo "learning failed; logs kept in $OUT" >&2' ERR
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq strace libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev libsecret-1-0 >/dev/null 2>&1
  mkdir /work && cd /src && tar --exclude=./.build --exclude=./.build-linux --exclude=./.artifacts --exclude=./Experiments/L02/.work --exclude=./Experiments/L04/.work -cf - . | tar -xf - -C /work
  useradd -m learner 2>/dev/null; chown -R learner /work /build
  su learner -c "cd /work && swift build --build-path /build --build-tests >/out/build.log 2>&1 && \
    KOALA_L07C_LEARN_SYSCALLS=1 strace -f -qq -o /out/trace swift test --build-path /build --skip-build \
      --filter aConfinedWorkerVerifiesItselfAndReachesBoot >/out/test.log 2>&1"
'
grep -q "passed" "$OUT/test.log" || { tail -20 "$OUT/test.log"; echo "learning run failed"; exit 1; }
# The Swift runtime's libdispatch worker threads, as for the broker (L04B4):
# a short run may start none, and without them a longer one spins on EPERM.
SWIFT_RUNTIME_THREADS="clone clone3 epoll_create1 epoll_ctl epoll_wait eventfd2 timerfd_create timerfd_settime madvise rt_sigprocmask clock_nanosleep"
{ python3 -I "$ROOT/scripts/strace_syscalls.py" /koala-manager "$OUT/trace"; printf '%s\n' $SWIFT_RUNTIME_THREADS; } \
  | sort -u | grep -vx getcpu > "$OUT/syscalls"
[ "$(wc -l < "$OUT/syscalls")" -ge 10 ] || { echo "no worker run found"; exit 1; }
python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaRuntime/WorkerConfinementProfile.swift" "$OUT/syscalls"
docker run --rm -v "$OUT":/o ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac rm -rf /o/trace
rm -rf "$OUT"
