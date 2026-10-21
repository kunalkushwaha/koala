#!/bin/bash
# L04B3: learns koala-net's seccomp allow-list on Linux from two workloads, in
# the pinned Swift image as a non-root user, both under `strace -f`:
#   1. the production path: the real koala-net started by the provider under
#      the rest of its confinement with every syscall allowed
#      (NetworkHelperConfinementTests, L04B3_LEARN_SYSCALLS=1): activation, a
#      published listener, an accepted connection;
#   2. the session's traffic paths: internal/session's Go tests (DNS, TCP and
#      UDP relays, publication, route changes), the same session code and Go
#      runtime koala-net runs.
# Writes the union (less getcpu, the canary) into
# Sources/KoalaNetwork/NetworkHelperProfile.swift. Review the diff.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
OUT="$(mktemp -d)"; chmod 777 "$OUT"
trap 'echo "learning failed; logs kept in $OUT" >&2' ERR
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq strace curl ca-certificates libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev python3 gcc >/dev/null 2>&1
  mkdir /work && cd /src && tar --exclude=./.build --exclude=./.build-linux --exclude=./.artifacts --exclude=./Experiments/L02/.work --exclude=./Experiments/L04/.work -cf - . | tar -xf - -C /work
  # Go and koala-net, as scripts/check-linux.sh builds them.
  GO=/build/go-1.26.2/go/bin/go
  if [ ! -x "$GO" ]; then
    mkdir -p /build/go-1.26.2 && curl -fsSL https://go.dev/dl/go1.26.2.linux-amd64.tar.gz -o /build/go-1.26.2/go.tar.gz
    echo "990e6b4bbba816dc3ee129eaeaf4b42f17c2800b88a2166c265ac1a200262282  /build/go-1.26.2/go.tar.gz" | sha256sum -c --quiet -
    tar -xzf /build/go-1.26.2/go.tar.gz -C /build/go-1.26.2 && rm /build/go-1.26.2/go.tar.gz
  fi
  useradd -m learner 2>/dev/null; chown -R learner /work /build
  su learner -c "cd /work/NetworkHelper && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE=/build/go-cache GOMODCACHE=/build/go-mod $GO build -trimpath -buildvcs=false -o /build/koala-net ./cmd/koala-net \
    && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE=/build/go-cache GOMODCACHE=/build/go-mod $GO test -buildvcs=false -c -o /build/session.test ./internal/session \
    && cd /work && swift build --build-path /build --build-tests >/out/build.log 2>&1 \
    && KOALA_NET_HELPER=/build/koala-net L04B3_LEARN_SYSCALLS=1 strace -f -qq -o /out/provider.trace \
         swift test --build-path /build --skip-build --filter theRealHelperRunsConfinedAndTheManagerAcceptsIt >/out/provider.log 2>&1 \
    && cd /work/NetworkHelper/internal/session && strace -f -qq -o /out/session.trace /build/session.test -test.count=1 >/out/session.log 2>&1"
'
grep -q "passed" "$OUT/provider.log" || { tail -20 "$OUT/provider.log"; echo "provider run failed"; exit 1; }
grep -qx "PASS" "$OUT/session.log" || { tail -20 "$OUT/session.log"; echo "session tests failed"; exit 1; }
# getcpu: the canary koala-net's own check calls; the filter answers it before the list.
{ python3 -I "$ROOT/scripts/strace_syscalls.py" /koala-net "$OUT/provider.trace"
  python3 -I "$ROOT/scripts/strace_syscalls.py" /session.test "$OUT/session.trace"; } \
  | sort -u | grep -vx getcpu > "$OUT/syscalls"
[ "$(wc -l < "$OUT/syscalls")" -ge 20 ] || { echo "too few syscalls found"; exit 1; }
python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaNetwork/NetworkHelperProfile.swift" "$OUT/syscalls"
docker run --rm -v "$OUT":/o ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac rm -rf /o/provider.trace /o/session.trace
rm -rf "$OUT"
