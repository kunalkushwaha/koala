#!/bin/bash
# L04B2: learns koala-image-extractor's seccomp allow-list on Linux, under the
# rest of its confinement (Landlock, no TCP, /proc read-only) with every
# syscall allowed: runs ExtractorConfinementTests' confined case with
# L04B2_LEARN_SYSCALLS=1 under `strace -f` in the pinned Swift image (as a
# non-root user, as check-linux.sh), follows the extractor's processes and
# threads from its own execve, and writes the union (less the exclusions
# below, each with its reason) into
# Sources/KoalaImage/ExtractorConfinement.swift. Review the diff.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
OUT="$(mktemp -d)"
trap 'echo "learning failed; logs kept in $OUT" >&2' ERR
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq strace libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
  mkdir /work && cd /src && tar --exclude=./.build --exclude=./.build-linux --exclude=./.artifacts --exclude=./Experiments/L02/.work --exclude=./Experiments/L04/.work -cf - . | tar -xf - -C /work
  useradd -m learner 2>/dev/null; chown -R learner /work /build; chmod 777 /out
  su learner -c "cd /work && swift build --build-path /build --build-tests >/out/build.log 2>&1 && \
    L04B2_LEARN_SYSCALLS=1 strace -f -qq -o /out/trace swift test --build-path /build --skip-build \
      --filter theConfinedExtractorInspectsAndBuildsARoot >/out/test.log 2>&1"
'
grep -q "passed" "$OUT/test.log" || { cat "$OUT/test.log" | tail -20; echo "learning run failed"; exit 1; }
# Seen but not granted, each for a reason:
#   getcpu: the canary verifyConfined calls; the filter answers it before the list.
#   socket, connect: syslog's attempt to reach /dev/log; the extractor needs no
#     socket, and with none it cannot reach any (Landlock does not cover Unix
#     path connects, L04A).
python3 -I "$ROOT/scripts/strace_syscalls.py" koala-image-extractor "$OUT/trace" \
  | grep -vxE 'getcpu|socket|connect' > "$OUT/syscalls"
[ "$(wc -l < "$OUT/syscalls")" -ge 10 ] || { echo "no extractor run found"; exit 1; }
python3 -I "$ROOT/scripts/write_syscall_list.py" "$ROOT/Sources/KoalaImage/ExtractorConfinement.swift" "$OUT/syscalls"
rm -rf "$OUT"
