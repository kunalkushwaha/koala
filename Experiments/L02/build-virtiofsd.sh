#!/bin/bash
# L02C1 (ADR 0006 D6): builds virtiofsd v1.13.3 from its pinned commit with
# --locked in a pinned Rust image, unpatched (Koala runs it as the user, so
# containerization's root-only capability patch does not apply). Prints one
# PASS/FAIL line per check and a RESULT line.
set -euo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}/virtiofsd"
REPO="https://gitlab.com/virtio-fs/virtiofsd.git"
TAG="v1.13.3"
COMMIT="bbf82173682a3e48083771a0a23331e5c23b4924"
IMAGE="rust@sha256:af306cfa71d987911a781c37b59d7d67d934f49684058f96cf72079c3626bfe0"  # 1.88-bookworm

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; }

mkdir -p "$WORK"
[ -d "$WORK/src/.git" ] || git clone -q --branch "$TAG" --depth 1 "$REPO" "$WORK/src"
actual="$(git -C "$WORK/src" rev-parse HEAD)"
[ "$actual" = "$COMMIT" ] && check "virtiofsd $TAG is commit $COMMIT" ok || { check "virtiofsd commit" no "$actual"; finish; }

docker run --rm -v "$WORK":/work "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null; apt-get install -y -qq libcap-ng-dev libseccomp-dev >/dev/null
  cp -a /work/src /tmp/src && cd /tmp/src
  cargo build --release --locked > /work/build.log 2>&1
  cp target/release/virtiofsd /work/virtiofsd
' && check "cargo build --release --locked" ok || { check "cargo build" no "see $WORK/build.log"; finish; }

version="$(docker run --rm -v "$WORK":/work "$IMAGE" /work/virtiofsd --version 2>&1 | head -1)"
[[ "$version" == *"1.13.3"* ]] && check "virtiofsd reports 1.13.3 ($version)" ok || check "virtiofsd version" no "$version"
echo "virtiofsd sha256 $(sha256sum "$WORK/virtiofsd" | awk '{print $1}')"
finish
