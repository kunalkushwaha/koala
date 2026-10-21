#!/bin/bash
# L02A (ADR 0006): builds containerization 0.47.0's `cctl` for Linux in the
# pinned Swift 6.3.3 image (L01). The boot smoke runs it in the same image.
# Prints one PASS/FAIL line per check and a RESULT line.
set -euo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}/cctl"
VOLUME="${L02_SOURCES_VOLUME:-koala-linux-build}"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }

mkdir -p "$WORK"
docker run --rm -v "$VOLUME":/sources:ro -v "$WORK":/out "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev e2fsprogs >/dev/null
  cp -a /sources/checkouts/containerization /tmp/containerization
  cd /tmp/containerization
  git rev-parse HEAD > /out/containerization.commit 2>/dev/null || true
  swift build -c release --product cctl > /out/build.log 2>&1
  cp "$(swift build -c release --show-bin-path)/cctl" /out/cctl
' && check "cctl build" ok || { check "cctl build" no "see $WORK/build.log"; echo "RESULT $pass passed, $fail failed"; exit 1; }
[ -x "$WORK/cctl" ] && check "cctl produced" ok || check "cctl produced" no
echo "containerization commit $(cat "$WORK/containerization.commit" 2>/dev/null || echo unknown)"
echo "cctl sha256 $(sha256sum "$WORK/cctl" | awk '{print $1}')"
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
