#!/bin/bash
# L04A: builds koala-confine and escape-probe (static, x86_64) in the pinned
# Ubuntu 24.04 image; the syscall-name table is generated from its kernel
# headers. Prints one PASS/FAIL line per check and a RESULT line.
set -uo pipefail
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUT="${L04_WORK:-$HERE/.work}/bin"
IMAGE="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # 24.04
pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
mkdir -p "$OUT"
docker run --rm -v "$HERE":/src:ro -v "$OUT":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq gcc libc6-dev linux-libc-dev >/dev/null 2>&1
  mkdir /b && cd /b
  { echo "static const struct { const char *name; int nr; } syscall_table[] = {"
    sed -n "s/^#define __NR_\([a-z0-9_]*\) \([0-9]*\)$/  {\"\1\", \2},/p" /usr/include/x86_64-linux-gnu/asm/unistd_64.h
    echo "  {\"fchmodat2\", 452},"
    echo "};"; } > syscalls.h
  cp /src/*.c .
  gcc -static -O2 -Wall -Wextra -Werror -o /out/koala-confine koala-confine.c
  gcc -static -O2 -Wall -Wextra -Werror -o /out/escape-probe escape-probe.c
  chown '"$(id -u):$(id -g)"' /out/koala-confine /out/escape-probe
  grep -c "{\"" syscalls.h > /out/syscall-count
  sed -n "s/^  {\"\([a-z0-9_]*\)\", [0-9]*},$/\1/p" syscalls.h > /out/all-syscalls.txt
  chown '"$(id -u):$(id -g)"' /out/all-syscalls.txt /out/syscall-count
' > "$OUT/build.log" 2>&1 && check "koala-confine and escape-probe build (-Wall -Wextra -Werror, static)" ok || check "build" no "see $OUT/build.log"
[ -x "$OUT/koala-confine" ] && echo "  syscall table: $(cat "$OUT/syscall-count") names; koala-confine sha256 $(sha256sum "$OUT/koala-confine" | cut -c1-16)…"
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
