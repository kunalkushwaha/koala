#!/bin/bash
# L05C: rebuild every Linux runtime file from pinned inputs and record how,
# as scripts/build-runtime.sh does on the Mac (R01A), for linux/amd64 and
# Cloud Hypervisor.
#
#   scripts/build-runtime-linux.sh [OUTPUT]
#
# OUTPUT (default .artifacts/runtime-linux/<UTC>-<id>) must not exist. Needs
# x86_64 Linux, Docker and the network. The steps are L02's recipes
# (Experiments/L02), as build-runtime.sh uses F02's and F08's:
#   1. the kernels, each checked against its pinned output digest: the full
#      profile's (build-kernel.sh) and, since R05B1, the lean profile's own
#      (build-lean-kernel.sh: Linux 6.18.60, Kata's recipe, an ELF for PVH)
#   2. vminitd, vmexec and init.ext4 from containerization 0.47.0 (build-initfs.sh)
#   3. the full root for amd64 (build-full-root.sh, F08's context and RootPack)
#   4. the lean base (the pinned Alpine, amd64) and writable template (RootPack)
#   5. the guest tools from the same context's builder stage
#   6. content manifests, provenance, licences and the validator
# Options, as environment variables:
#   KOALA_RUNTIME_NO_CACHE=1   build images with docker --no-cache
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
L02="$ROOT/Experiments/L02"
OUT="${1:-$ROOT/.artifacts/runtime-linux/$(date -u +%Y%m%dT%H%M%SZ)-$(cat /proc/sys/kernel/random/uuid | cut -c1-8)}"
SWIFT="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
RUNNER="koala-l02-runner:1"
ALPINE="ghcr.io/linuxcontainers/alpine@sha256:28a33e0390da2b341d05e53803c6766977039baedfc8a82a4910d5acc4755b66"  # as F02
KERNEL_OUTPUT_SHA="742a3334c7d13ac8fbfcf861f3fdc6bc47ed139f1c22c48b31547585b84951de"  # R05B3: vmlinux-x86_64 (full; 6.18.60, an ELF for PVH)
LEAN_KERNEL_OUTPUT_SHA="df890fed072797d2719024b93842ea538b75667638f7d973ffcc43335d8e3e92"  # R05B1: vmlinux-lean-x86_64
ADAPTER_COMMIT="bc994b88df46207fad7775b0eabc51947e315881"  # containerization 0.47.0 (GuestAdapter.commit)
NO_CACHE="${KOALA_RUNTIME_NO_CACHE:+--no-cache}"

[[ "$(uname -s)/$(uname -m)" == Linux/x86_64 ]] || { echo "build-runtime-linux: needs x86_64 Linux" >&2; exit 1; }
docker version >/dev/null 2>&1 || { echo "build-runtime-linux: Docker is not running" >&2; exit 1; }
[[ ! -e "$OUT" ]] || { echo "build-runtime-linux: $OUT already exists" >&2; exit 1; }
mkdir -p "$OUT/lean" "$OUT/full" "$OUT/guest-tools" "$OUT/content" "$OUT/logs" "$OUT/.work"
OUT="$(CDPATH= cd -- "$OUT" && pwd)"
WORK="$OUT/.work"
echo "build-runtime-linux: $OUT" >&2
fail() { echo "build-runtime-linux: $1; see $OUT/logs" >&2; exit 1; }
step() { local name="$1"; shift; "$@" >"$OUT/logs/$name.txt" 2>&1 || fail "$name failed"; }

# The guest agent's source: apple/containerization 0.47.0, in its own volume.
# (L07B: Koala's own checkout is now the fork with host-side fixes; vminitd
# embeds its source commit and tag, so it is built from 0.47.0 itself.)
SOURCES=koala-runtime-sources
docker volume create "$SOURCES" >/dev/null
docker run --rm -v "$SOURCES":/sources "$SWIFT" bash -c '
  set -e
  C=/sources/checkouts/containerization
  if [ "$(git -C $C rev-parse HEAD 2>/dev/null)" != "'"$ADAPTER_COMMIT"'" ]; then
    rm -rf $C && mkdir -p /sources/checkouts
    git clone -q --branch 0.47.0 https://github.com/apple/containerization.git $C
  fi' >"$OUT/logs/sources.txt" 2>&1 || fail "fetching containerization 0.47.0"
commit="$(docker run --rm -v "$SOURCES":/sources:ro "$SWIFT" git -C /sources/checkouts/containerization rev-parse HEAD 2>/dev/null || true)"
[[ "$commit" == "$ADAPTER_COMMIT" ]] || fail "the containerization source is $commit, not $ADAPTER_COMMIT"
# The runner: the pinned Swift image plus the libraries RootPack links against.
if ! docker image inspect "$RUNNER" >/dev/null 2>&1; then
  printf 'FROM %s\nRUN apt-get update -qq && apt-get install -y -qq libarchive13t64 libbz2-1.0 liblzma5 libssl3t64 e2fsprogs >/dev/null\n' "$SWIFT" \
    | docker build -q -t "$RUNNER" - >/dev/null || fail "runner image"
fi

# 1-3. L02's recipes, each into this build's work directory.
export L02_WORK="$WORK" L02_SOURCES_VOLUME="$SOURCES" KOALA_F08_DOCKER_FLAGS="$NO_CACHE"
step kernel "$L02/build-kernel.sh"
step lean-kernel "$L02/build-lean-kernel.sh"
step initfs "$L02/build-initfs.sh"
step full-root "$L02/build-full-root.sh"
[[ "$(sha256sum <"$WORK/kernel/vmlinux-x86_64" | cut -d' ' -f1)" == "$KERNEL_OUTPUT_SHA" ]] \
  || fail "the kernel does not match its pinned digest $KERNEL_OUTPUT_SHA"
[[ "$(sha256sum <"$WORK/kernel-lean/vmlinux-lean-x86_64" | cut -d' ' -f1)" == "$LEAN_KERNEL_OUTPUT_SHA" ]] \
  || fail "the lean kernel does not match its pinned digest $LEAN_KERNEL_OUTPUT_SHA"
cp "$WORK/kernel-lean/vmlinux-lean-x86_64" "$OUT/lean/vmlinux.container"
cp "$WORK/kernel/vmlinux-x86_64" "$OUT/full/vmlinux-x86_64"
cp "$WORK/initfs/initfs.ext4" "$OUT/lean/init.ext4"
cp --sparse=always "$WORK/full/root-8192.ext4" "$OUT/full/root-8192.ext4"
cp "$WORK/full/package-lock.txt" "$OUT/full/package-lock.txt"

# 4. The lean base (Alpine for amd64, by digest) and the writable template, as
#    F02 makes them: 256 MiB and 128 MiB.
step lean-base python3 -I "$SCRIPT_DIR/oci_layer.py" "$ALPINE" amd64 "$WORK/alpine"
layers=$(python3 -I -c 'import json,sys; print(" ".join(f"/alpine/layer-{i}.tar.gz" for i in range(len(json.load(open(sys.argv[1]))["layers"]))))' "$WORK/alpine/layers.json")
# shellcheck disable=SC2086  # a word list of layer paths
step lean-pack docker run --rm -v "$WORK/full/RootPack:/RootPack:ro" -v "$WORK/alpine:/alpine:ro" -v "$OUT/lean:/lean" \
  "$RUNNER" bash -c "/RootPack layers /lean/base.ext4 256 $layers && /RootPack empty /lean/writable.ext4 128"
# vminitd and vmexec without .swift_modhash (per-module hashes the Swift
# compiler makes anew on every build) and the build ID derived from it: two
# builds agree on the rest, byte for byte (validate_r01a.py compare).
step agent-normalize docker run --rm -v "$WORK/initfs:/initfs" "$RUNNER" sh -c '
  for f in vminitd vmexec; do
    objcopy --remove-section .swift_modhash --remove-section .note.gnu.build-id /initfs/$f /initfs/$f.normalized
  done'
python3 -I - "$OUT" "$WORK" <<'PY'
import hashlib, json, sys
out, work = sys.argv[1], sys.argv[2]
sha = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
alpine = json.load(open(f"{work}/alpine/layers.json"))
manifest = {
    "vminitdSHA256": sha(f"{work}/initfs/vminitd"), "vmexecSHA256": sha(f"{work}/initfs/vmexec"),
    "vminitdNormalizedSHA256": sha(f"{work}/initfs/vminitd.normalized"),
    "vmexecNormalizedSHA256": sha(f"{work}/initfs/vmexec.normalized"),
    "baseReference": alpine["reference"], "baseDigest": alpine["indexDigest"],
    "basePlatformDigest": alpine["manifestDigest"], "baseLayers": alpine["layers"],
    "kernelSHA256": sha(f"{out}/lean/vmlinux.container"), "initSHA256": sha(f"{out}/lean/init.ext4"),
    "baseSHA256": sha(f"{out}/lean/base.ext4"), "writableSHA256": sha(f"{out}/lean/writable.ext4"),
}
open(f"{out}/lean/manifest.json", "w").write(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
PY

# 5. Guest helpers and busybox from the locked builder stage (the full root's context).
TAG="koala-runtime-tools:$(basename "$OUT" | tr 'A-Z' 'a-z')"
# shellcheck disable=SC2086
step guest-tools docker build $NO_CACHE --platform linux/amd64 --provenance=false --target subreaper-builder \
  --tag "$TAG" "$WORK/full/context"
CONTAINER="$(docker create --platform linux/amd64 "$TAG")"
for tool in busybox koala-exec-status koala-transfer koala-host-exec koala-subreaper koala-init; do
  docker cp -q "$CONTAINER:/$tool" "$OUT/guest-tools/$tool"
done
docker rm "$CONTAINER" >/dev/null
docker run --rm --platform linux/amd64 "$TAG" dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' \
  busybox-static gcc-13 libc6-dev >"$OUT/content/guest-tools-packages.tsv"
docker rmi "$TAG" >/dev/null

# R05B2: koala-init in the lean init file system, root's and 0755, where the
# kernel runs it first (init=/sbin/koala-init); the runtime then says so with
# guest protocol 1.1, and the manifest's init digest is the new image's.
step lean-koala-init docker run --rm -v "$OUT:/out" "$RUNNER" sh -c '
  debugfs -w -R "write /out/guest-tools/koala-init /sbin/koala-init" /out/lean/init.ext4 &&
  for field in "mode 0100755" "uid 0" "gid 0"; do debugfs -w -R "set_inode_field /sbin/koala-init $field" /out/lean/init.ext4; done &&
  debugfs -R "stat /sbin/koala-init" /out/lean/init.ext4'
python3 -I - "$OUT" <<'PY'
import hashlib, json, sys
out = sys.argv[1]
path = f"{out}/lean/manifest.json"
manifest = json.load(open(path))
manifest["initSHA256"] = hashlib.sha256(open(f"{out}/lean/init.ext4", "rb").read()).hexdigest()
manifest["koalaInitSHA256"] = hashlib.sha256(open(f"{out}/guest-tools/koala-init", "rb").read()).hexdigest()
manifest["guestProtocolMaximum"] = {"major": 1, "minor": 1}
open(path, "w").write(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
PY

# R05B4A: every ext4 image's bytes depend only on its content (a fixed UUID,
# hash seed and times; ext4_normalize.py), after the last write to each; the
# lean manifest's digests are the normalized images'.
for image in lean/init.ext4:lean-init lean/base.ext4:lean-base lean/writable.ext4:lean-writable \
             full/root-8192.ext4:full-root; do
  step "normalize-${image#*:}" python3 -I "$SCRIPT_DIR/ext4_normalize.py" "$OUT/${image%%:*}" "${image#*:}" --runner "$RUNNER"
done
python3 -I - "$OUT" <<'PY'
import hashlib, json, sys
out = sys.argv[1]
path = f"{out}/lean/manifest.json"
manifest = json.load(open(path))
sha = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
for key, file in (("initSHA256", "init"), ("baseSHA256", "base"), ("writableSHA256", "writable")):
    manifest[key] = sha(f"{out}/lean/{file}.ext4")
open(path, "w").write(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
PY

# 6. Base image packages (for lock coverage), the root's content, provenance,
#    licences and the validator.
UBUNTU="$(sed -n 's/^ARG UBUNTU_IMAGE=//p' "$ROOT/Experiments/F08/Guest/Dockerfile")"
docker run --rm --platform linux/amd64 "$UBUNTU" dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' \
  | LC_ALL=C sort >"$OUT/content/base-packages.tsv"
ROOT_TAR="$WORK/full/ubuntu-24.04-full-amd64-v1.tar"
python3 -I "$SCRIPT_DIR/runtime_provenance.py" tar-manifest "$ROOT_TAR" "$OUT/content/full-root.tsv" 2>>"$OUT/logs/content.txt"
python3 -I "$SCRIPT_DIR/runtime_provenance.py" record-linux "$OUT" 2>>"$OUT/logs/content.txt"
python3 -I "$SCRIPT_DIR/runtime_licenses.py" --linux "$OUT" "$ROOT_TAR" 2>>"$OUT/logs/content.txt"  # R01B
python3 -I "$SCRIPT_DIR/validate_r01a.py" check-linux "$OUT" | tee "$OUT/validator.txt" >&2

# The work directory holds the sources, the exported root and a second copy
# of the root image; its logs are kept. Containers wrote some files as root.
docker run --rm -v "$OUT":/out "$SWIFT" chown -R "$(id -u):$(id -g)" /out
for log in "$WORK"/*/*.log "$WORK"/full/content-manifest.sha256; do
  [[ -f "$log" ]] && cp "$log" "$OUT/logs/$(basename "$(dirname "$log")")-$(basename "$log")"
done
rm -rf "$WORK"
printf '%s\n' "$OUT"
