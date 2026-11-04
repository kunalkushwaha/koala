#!/bin/bash
# L04B4: learns koala-broker's seccomp allow-list on Linux: the real broker
# started by the supervisor under the rest of its confinement with every
# syscall allowed (BrokerConfinementTests, L04B4_LEARN_SYSCALLS=1), under
# `strace -f` in the pinned Swift image as a non-root user. Writes the list
# (less getcpu, the canary; plus the Swift runtime's dispatch-thread calls,
# below) into Sources/KoalaNetwork/BrokerProfile.swift.
# Review the diff. The run includes a credential round trip (L06D3a), a
# relayed request to a pinned local HTTPS upstream (L06D3b), and (C27) a POST
# with a body to a plain-HTTP server on this computer, which writes with
# writev where TLS doesn't.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
OUT="$(mktemp -d)"; chmod 777 "$OUT"
trap 'echo "learning failed; logs kept in $OUT" >&2' ERR
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq strace libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
  mkdir /work && cd /src && tar --exclude=./.build --exclude=./.build-linux --exclude=./.artifacts --exclude=./Experiments/L02/.work --exclude=./Experiments/L04/.work -cf - . | tar -xf - -C /work
  useradd -m learner 2>/dev/null; chown -R learner /work /build
  su learner -c "cd /work && swift build --build-path /build --build-tests >/out/build.log 2>&1 && \
    L04B4_LEARN_SYSCALLS=1 strace -f -qq -o /out/trace swift test --build-path /build --skip-build \
      --filter \"theRealBrokerRunsConfinedAndTheSupervisorAcceptsIt|theConfinedBrokerPostsToAServerOnThisComputer\" \
      >/out/test.log 2>&1"
'
grep -q "Test run with 2 tests.* passed" "$OUT/test.log" || { tail -20 "$OUT/test.log"; echo "learning run failed"; exit 1; }
# getcpu: the canary the broker's own check calls; the filter answers it before the list.
# The Swift runtime's libdispatch worker threads: this short run starts none,
# but a longer one may, and without these the broker spins on EPERM and
# crashes (as the extractor did, L04B2). These are the calls the extractor's
# dispatch threads were seen to make.
SWIFT_RUNTIME_THREADS="clone clone3 epoll_create1 epoll_ctl epoll_wait eventfd2 timerfd_create timerfd_settime madvise rt_sigprocmask clock_nanosleep"
# L06D3b: glibc's DNS resolver (a UDP query to the nameserver). The learning
# run's upstream is localhost, which /etc/hosts answers, so it never sends a
# query; a real upstream name does. Seen with a real name (api.github.com)
# under the broker's confinement with every call allowed: these two were
# the only calls beyond the learned list (docs/tasks/L06D3b.md).
DNS_RESOLVER="sendmmsg recvfrom"
{ python3 -I "$ROOT/scripts/strace_syscalls.py" /koala-broker "$OUT/trace"; printf '%s\n' $SWIFT_RUNTIME_THREADS $DNS_RESOLVER; } \
  | sort -u | grep -vx getcpu > "$OUT/syscalls"
[ "$(wc -l < "$OUT/syscalls")" -ge 10 ] || { echo "no broker run found"; exit 1; }
python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaNetwork/BrokerProfile.swift" "$OUT/syscalls"
docker run --rm -v "$OUT":/o ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac rm -rf /o/trace
rm -rf "$OUT"
