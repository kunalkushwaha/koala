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
  mkdir /work && cd /src && tar --exclude=./.build --exclude=./.build-linux --exclude=./Experiments/L02/.work --exclude=./Experiments/L04/.work -cf - . | tar -xf - -C /work
  useradd -m learner 2>/dev/null; chown -R learner /work /build; chmod 777 /out
  su learner -c "cd /work && swift build --build-path /build --build-tests >/out/build.log 2>&1 && \
    L04B2_LEARN_SYSCALLS=1 strace -f -qq -o /out/trace swift test --build-path /build --skip-build \
      --filter theConfinedExtractorInspectsAndBuildsARoot >/out/test.log 2>&1"
'
grep -q "passed" "$OUT/test.log" || { cat "$OUT/test.log" | tail -20; echo "learning run failed"; exit 1; }
python3 -I - "$OUT/trace" "$ROOT/Sources/KoalaImage/ExtractorConfinement.swift" <<'PY'
import re, sys
extractor, pending, names = set(), set(), set()
for line in open(sys.argv[1], errors="replace"):
    # strace -f splits a call another thread interrupts: "name(... <unfinished ...>"
    # then "<... name resumed>...) = result".
    resumed = re.match(r"(\d+)\s+<\.\.\. ([a-z0-9_]+) resumed>(.*)", line)
    if resumed:
        pid, name, rest = int(resumed.group(1)), resumed.group(2), resumed.group(3)
        if name == "execve" and pid in pending:
            pending.discard(pid)
            if re.search(r"=\s*0\s*$", rest):
                extractor.add(pid)
        # A thread or child whose clone returned on a resumed line is the
        # extractor's too (missing this lost the dispatch threads' calls).
        child = re.search(r"=\s*(\d+)\s*$", rest)
        if pid in extractor and name in ("clone", "clone3", "fork", "vfork") and child:
            extractor.add(int(child.group(1)))
        continue
    m = re.match(r"(\d+)\s+([a-z0-9_]+)\((.*)", line)
    if not m:
        continue
    pid, name, rest = int(m.group(1)), m.group(2), m.group(3)
    if name == "execve" and "koala-image-extractor" in rest.split(",")[0]:
        if rest.rstrip().endswith("<unfinished ...>"):
            pending.add(pid)
        elif re.search(r"=\s*0\s*$", rest):
            extractor.add(pid)
        continue
    if pid in extractor:
        names.add(name)
        child = re.search(r"=\s*(\d+)\s*$", rest)
        if name in ("clone", "clone3", "fork", "vfork") and child:
            extractor.add(int(child.group(1)))
# Seen but not granted, each for a reason:
#   getcpu: the canary verifyConfined calls; the filter answers it before the list.
#   socket, connect: syslog's attempt to reach /dev/log; the extractor needs no
#     socket, and with none it cannot reach any (Landlock does not cover Unix
#     path connects, L04A).
names -= {"getcpu", "socket", "connect"}
if not extractor or len(names) < 10:
    sys.exit(f"no extractor run found ({len(extractor)} processes, {len(names)} syscalls)")
listing = "[\n" + "".join(f'        "{n}",\n' for n in sorted(names)) + "    ]"
path = sys.argv[2]
text = open(path).read()
text = re.sub(r"static let syscalls: \[String\] = .*?(\n    \n|\]\n)", "static let syscalls: [String] = " + listing + "\n", text, count=1, flags=re.S)
open(path, "w").write(text)
print(f"{len(names)} syscalls from {len(extractor)} extractor processes and threads")
PY
rm -rf "$OUT"
