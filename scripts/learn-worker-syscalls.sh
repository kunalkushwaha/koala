#!/bin/bash
# L07C, L07D: learns the Linux worker's seccomp allow-list from the real
# worker (`koala-manager worker`) launched confined by ProductionWorkerRuntime
# with every syscall allowed, booting a lean VM with Cloud Hypervisor on this
# host's KVM (scripts/test-l07d.sh in learning mode, under `strace -f`). The
# worker's children (cloud-hypervisor, virtiofsd) inherit its filter, so their
# calls are learned too. Writes the list into
# Sources/KoalaRuntime/WorkerConfinementProfile.swift (and, L07E2, the lists of
# cloud-hypervisor and virtiofsd under their own profiles into
# Sources/KoalaWorker/*SyscallList.swift), less:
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
LIST="$(mktemp)"
{ python3 -I "$ROOT/scripts/strace_syscalls.py" /koala-manager "$TRACE"; printf '%s\n' $SWIFT_RUNTIME_THREADS; } \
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
rm -f "$LIST" "$TRACE"
