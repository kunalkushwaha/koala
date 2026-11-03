#!/bin/bash
# Rebuild every runtime file from pinned inputs and record how (R01A).
#
#   scripts/build-runtime.sh [OUTPUT]
#
# OUTPUT (default .artifacts/runtime/<UTC>-<id>) must not exist. Needs macOS on
# Apple silicon, Docker and the network (the package cache makes reruns offline
# for packages). Options, as environment variables:
#   KOALA_RUNTIME_NO_CACHE=1        build images with docker --no-cache
#   KOALA_RUNTIME_REBUILD_KERNEL=1  rebuild the full kernel instead of reusing a
#                                   cached build (it is pinned to its digest)
# Side effect: like the harnesses, this refreshes .artifacts/f08/runtime.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUT="${1:-$ROOT/.artifacts/runtime/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | cut -c1-8 | tr 'A-Z' 'a-z')}"
F08="$ROOT/.artifacts/f08"
NO_CACHE="${KOALA_RUNTIME_NO_CACHE:+--no-cache}"
# R05B1 on the Mac (MAC08): the lean profile's kernel is Koala's own, Linux
# 6.18.60 built Kata's way (Experiments/L02/build-lean-kernel.sh arm64), no
# longer Kata's prebuilt binary. Reproducible; the build fails unless it
# matches this pin.
LEAN_KERNEL_OUTPUT_SHA="d3e12c7273eb564e7e5c0ccaee34f6dd2bb1ca70bce39738a58d8ec967c3c0d0"  # Image-lean-arm64

[[ "$(uname -s)/$(uname -m)" == Darwin/arm64 ]] || { echo "build-runtime: needs macOS on Apple silicon" >&2; exit 1; }
docker version >/dev/null 2>&1 || { echo "build-runtime: Docker is not running" >&2; exit 1; }
[[ ! -e "$OUT" ]] || { echo "build-runtime: $OUT already exists" >&2; exit 1; }
mkdir -p "$OUT/lean" "$OUT/full" "$OUT/guest-tools" "$OUT/content" "$OUT/logs"
echo "build-runtime: $OUT" >&2

# Every locked package, verified, into the Docker context.
python3 "$SCRIPT_DIR/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" | tee "$OUT/logs/packages.txt" >&2

# 1. Lean: our kernel (built and checked against its pin), vminit and alpine
#    (by digest).
"$ROOT/Experiments/L02/build-lean-kernel.sh" arm64 >"$OUT/logs/lean-kernel.txt" 2>&1 \
  || { echo "build-runtime: the lean kernel build failed; see $OUT/logs/lean-kernel.txt" >&2; exit 1; }
LEAN_KERNEL="$ROOT/Experiments/L02/.work/kernel-lean-arm64/Image-lean-arm64"
[[ "$(shasum -a 256 "$LEAN_KERNEL" | cut -d' ' -f1)" == "$LEAN_KERNEL_OUTPUT_SHA" ]] \
  || { echo "build-runtime: the lean kernel does not match its pinned digest $LEAN_KERNEL_OUTPUT_SHA" >&2; exit 1; }
# Registry pulls can drop the connection; a failed attempt leaves nothing behind.
for attempt in 1 2 3; do
  rm -rf "$OUT/lean"
  KOALA_F02_KERNEL="$LEAN_KERNEL" "$SCRIPT_DIR/prepare-f02.sh" "$OUT/lean" >>"$OUT/logs/lean.txt" 2>&1 && break
  [[ "$attempt" == 3 ]] && { echo "build-runtime: lean step failed; see $OUT/logs/lean.txt" >&2; exit 1; }
  echo "build-runtime: lean step attempt $attempt failed; retrying" >&2; sleep 10
done
rm -rf "$OUT/lean/oci-store"

# 2. Full kernel, reused only when it matches its pinned output digest.
if [[ -n "${KOALA_RUNTIME_REBUILD_KERNEL:-}" ]]; then rm -f "$F08/kernel/build-input-sha256.txt"; fi
"$SCRIPT_DIR/prepare-f08-kernel.sh" >"$OUT/logs/full-kernel.txt" 2>&1

# 3. Full root from the locked packages.
KOALA_F02_ARTIFACTS="$OUT/lean" KOALA_F08_FORCE=1 KOALA_F08_DOCKER_FLAGS="$NO_CACHE" \
  "$SCRIPT_DIR/prepare-f08.sh" >"$OUT/logs/full-root.txt" 2>&1
cp -c "$F08/runtime/root-8192.ext4" "$OUT/full/root-8192.ext4"
cp "$F08/runtime/package-lock.txt" "$OUT/full/package-lock.txt"
cp "$F08/kernel/vmlinux-arm64" "$OUT/full/vmlinux-arm64"
python3 "$SCRIPT_DIR/runtime_provenance.py" tar-manifest \
  "$F08/downloads/ubuntu-24.04-full-arm64-v1.tar" "$OUT/content/full-root.tsv"

# 4. Guest helpers and busybox from the locked builder stage.
TAG="koala-runtime-tools:$(basename "$OUT")"
# shellcheck disable=SC2086
docker build $NO_CACHE --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag "$TAG" "$ROOT/Experiments/F08/Guest" >"$OUT/logs/guest-tools.txt" 2>&1
CONTAINER="$(docker create "$TAG")"
for tool in busybox koala-exec-status koala-transfer koala-host-exec koala-subreaper; do
  docker cp -q "$CONTAINER:/$tool" "$OUT/guest-tools/$tool"
done
docker rm "$CONTAINER" >/dev/null
docker run --rm "$TAG" dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' busybox-static gcc-13 libc6-dev \
  >"$OUT/content/guest-tools-packages.tsv"
docker rmi "$TAG" >/dev/null

# 5. Base image packages (for lock coverage) and provenance.
docker run --rm --platform linux/arm64 "$(sed -n 's/^ARG UBUNTU_IMAGE=//p' "$ROOT/Experiments/F08/Guest/Dockerfile")" \
  dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | LC_ALL=C sort >"$OUT/content/base-packages.tsv"
# Provenance first: the licence step reads it (R01D, issue #84).
python3 "$SCRIPT_DIR/runtime_provenance.py" record "$OUT"
python3 "$SCRIPT_DIR/runtime_licenses.py" "$OUT" "$F08/downloads/ubuntu-24.04-full-arm64-v1.tar"  # R01B
python3 "$SCRIPT_DIR/validate_r01a.py" check "$OUT" | tee "$OUT/validator.txt" >&2
printf '%s\n' "$OUT"
