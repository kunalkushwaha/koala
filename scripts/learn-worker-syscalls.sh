#!/bin/bash
# L07C, L07D: learns the Linux worker's seccomp allow-list from the real
# worker (`koala-manager worker`) launched confined by ProductionWorkerRuntime
# with every syscall allowed, booting a lean VM with Cloud Hypervisor on this
# host's KVM (scripts/test-l07d.sh in learning mode, under `strace -f`). The
# worker's children (cloud-hypervisor, virtiofsd) inherit its filter, so their
# calls are learned too. Writes the list into
# Sources/KoalaRuntime/WorkerConfinementProfile.swift (and, L07E2, the lists of
# cloud-hypervisor and virtiofsd under their own profiles into
# Sources/KoalaWorker/*SyscallList.swift; L07F2, the network device's, from its
# VM run and from the vhostuser package's Go tests, the same device code and Go
# runtime, whose calls the worker's list then includes too), less:
#   getcpu      the canary the worker's own check calls
#   io_uring_*  its operations bypass seccomp (L04A); Cloud Hypervisor then
#               uses its other I/O paths
# and plus the Swift runtime's dispatch-thread calls. Review the diff. Build
# the tests first (scripts/check-linux.sh).
#
#   learn-worker-syscalls.sh RUNTIME_BUILD RELEASE
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
RESULT="$(KOALA_L07D_LEARN=1 "$ROOT/scripts/test-l07d.sh" "$@")"
echo "$RESULT"
TRACE="$(echo "$RESULT" | sed -n 's/^learning run passed: //p')"
[ -f "$TRACE" ] || { echo "no trace"; exit 1; }
SWIFT_RUNTIME_THREADS="clone clone3 epoll_create1 epoll_ctl epoll_wait eventfd2 timerfd_create timerfd_settime madvise rt_sigprocmask clock_nanosleep"
# L07F2: Go's runtime calls the device makes only now and then: goroutine
# preemption signals itself (tgkill) and returns from every handler
# (rt_sigreturn); the scheduler and the collector (koala-net's own list has
# them all, L04B3).
GO_RUNTIME="rt_sigreturn tgkill sched_yield nanosleep futex madvise mmap munmap"
# L07F2: the vhostuser tests under strace, in the pinned Go image.
GOTRACE="$(mktemp -d)"; chmod 777 "$GOTRACE"
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$GOTRACE":/out -w /src/NetworkHelper \
  -e GOMODCACHE=/build/go-mod -e GOCACHE=/build/go-cache-learn -e GOFLAGS=-mod=readonly -e CGO_ENABLED=0 \
  golang@sha256:47ce5636e9936b2c5cbf708925578ef386b4f8872aec74a67bd13a627d242b19 sh -c '
  apt-get -qq update >/dev/null && apt-get -qq install -y strace >/dev/null 2>&1
  go test -buildvcs=false -c -o /tmp/vhostuser.test ./internal/vhostuser && cd internal/vhostuser \
    && strace -f -qq -o /out/vhostuser.trace /tmp/vhostuser.test -test.count=1 >/out/vhostuser.log 2>&1'
grep -qx PASS "$GOTRACE/vhostuser.log" || { tail -20 "$GOTRACE/vhostuser.log"; echo "vhostuser tests failed"; exit 1; }
DEVICE="$(mktemp)"
# The quote ends the path: /tools/koala-net-session is the session's copy.
{ python3 -I "$ROOT/scripts/strace_syscalls.py" '/tools/koala-net"' "$TRACE"
  python3 -I "$ROOT/scripts/strace_syscalls.py" '/vhostuser.test' "$GOTRACE/vhostuser.trace"
  printf '%s\n' $GO_RUNTIME; } \
  | sort -u | grep -vx getcpu | grep -v '^io_uring' > "$DEVICE"
[ "$(wc -l < "$DEVICE")" -ge 10 ] || { echo "no network device run found"; exit 1; }
python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaWorker/KoalaNetDeviceSyscallList.swift" "$DEVICE"
LIST="$(mktemp)"
{ python3 -I "$ROOT/scripts/strace_syscalls.py" /koala-manager "$TRACE"; printf '%s\n' $SWIFT_RUNTIME_THREADS; cat "$DEVICE"; } \
  | sort -u | grep -vx getcpu | grep -v '^io_uring' > "$LIST"
[ "$(wc -l < "$LIST")" -ge 10 ] || { echo "no worker run found"; exit 1; }
python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaRuntime/WorkerConfinementProfile.swift" "$LIST"
# L07E2: each hypervisor program's own list (koala-confine runs them from the
# harness's tools directory), from its execve on. The worker's filter applies
# to them too, so its list (written above) already holds their calls.
for program in cloud-hypervisor:CloudHypervisor virtiofsd:Virtiofsd; do
  python3 -I "$ROOT/scripts/strace_syscalls.py" "/tools/${program%%:*}" "$TRACE" \
    | sort -u | grep -vx getcpu | grep -v '^io_uring' > "$LIST"
  [ "$(wc -l < "$LIST")" -ge 10 ] || { echo "no ${program%%:*} run found"; exit 1; }
  python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaWorker/${program##*:}SyscallList.swift" "$LIST"
done
rm -f "$LIST" "$DEVICE" "$TRACE"; rm -rf "$GOTRACE"
