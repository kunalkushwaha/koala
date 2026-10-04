#!/bin/bash
# W04A2A: koala-transfer guest agent against real POSIX filesystems.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w04a2a/evidence/$STAMP"
BUILD="${KOALA_W04A2A_BUILD:-$ROOT/.artifacts/w02c/build}"
SOURCE="$ROOT/Experiments/F08/Guest/koala-transfer.c"
UBUNTU_IMAGE="docker.io/library/ubuntu@sha256:a853f94d226358a79c740cfc7bce0c289748f3fe3488d921d038ccd752c61b60"
mkdir -p "$EVIDENCE/macos" "$EVIDENCE/linux" "$EVIDENCE/mutants"
chmod 700 "$EVIDENCE"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w04a2a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w04a2a/swiftpm-module-cache"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/koala-w04a2a.XXXXXX")"
cleanup() { chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

# macOS (APFS): shipped build and fault-hook test build.
cc -O2 -Wall -Wextra -Werror -o "$EVIDENCE/macos/koala-transfer" "$SOURCE"
cc -O2 -Wall -Wextra -Werror -DKOALA_TRANSFER_FAULTS -o "$EVIDENCE/macos/koala-transfer-faults" "$SOURCE"
if strings "$EVIDENCE/macos/koala-transfer" | grep -q KOALA_TRANSFER_FAULT; then
  echo "shipped build contains fault hooks" >&2; exit 1
fi
python3 "$SCRIPT_DIR/transfer_agent_harness.py" "$EVIDENCE/macos/koala-transfer" \
  "$EVIDENCE/macos/koala-transfer-faults" "$WORK/macos" "$EVIDENCE/macos/results.json" \
  | tee "$EVIDENCE/macos/harness.txt"

# Negative controls: the harness must fail agents that follow links or skip checksums.
sed 's/O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC/O_RDONLY | O_DIRECTORY | O_CLOEXEC/' \
  "$SOURCE" >"$WORK/follow.c"
sed 's/if (memcmp(digest, r->open_entry->digest, 32) != 0) fail("TRANSFER_CHECKSUM");//' \
  "$SOURCE" >"$WORK/nocheck.c"
for mutant in follow nocheck; do
  ! cmp -s "$SOURCE" "$WORK/$mutant.c" || { echo "mutant $mutant unchanged" >&2; exit 1; }
  cc -O2 -o "$WORK/$mutant" "$WORK/$mutant.c"
  cc -O2 -DKOALA_TRANSFER_FAULTS -o "$WORK/$mutant-faults" "$WORK/$mutant.c"
  python3 "$SCRIPT_DIR/transfer_agent_harness.py" "$WORK/$mutant" "$WORK/$mutant-faults" \
    "$WORK/mutant-$mutant" "$EVIDENCE/mutants/$mutant.json" >"$EVIDENCE/mutants/$mutant.txt" || true
done

# Linux: static build with the guest toolchain image, run as root on overlayfs
# and tmpfs and as an unprivileged user on tmpfs.
docker build -q --build-arg UBUNTU_IMAGE="$UBUNTU_IMAGE" -t koala-w04a2a-linux - >"$EVIDENCE/linux/image.txt" <<'DOCKER'
ARG UBUNTU_IMAGE
FROM ${UBUNTU_IMAGE}
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev python3 && rm -rf /var/lib/apt/lists/*
DOCKER
docker run --rm -v "$ROOT/Experiments/F08/Guest:/src:ro" -v "$SCRIPT_DIR:/scripts:ro" \
  -v "$EVIDENCE/linux:/out" --tmpfs /work:exec,mode=1777 koala-w04a2a-linux sh -ec '
cc -static -O2 -Wall -Wextra -Werror -o /out/koala-transfer /src/koala-transfer.c
cc -static -O2 -Wall -Wextra -Werror -DKOALA_TRANSFER_FAULTS -o /out/koala-transfer-faults /src/koala-transfer.c
uname -a >/out/uname.txt
python3 /scripts/transfer_agent_harness.py /out/koala-transfer /out/koala-transfer-faults /tmp/overlay-root /out/overlay-root.json >/out/overlay-root.txt
python3 /scripts/transfer_agent_harness.py /out/koala-transfer /out/koala-transfer-faults /work/tmpfs-root /out/tmpfs-root.json >/out/tmpfs-root.txt
cp /out/koala-transfer /out/koala-transfer-faults /work/
setpriv --reuid=65534 --regid=65534 --clear-groups python3 /scripts/transfer_agent_harness.py /work/koala-transfer /work/koala-transfer-faults /work/tmpfs-user /work/user.json >/out/tmpfs-user.txt
cp /work/user.json /out/tmpfs-user.json
' 2>&1 | tee "$EVIDENCE/linux/run.txt"
file "$EVIDENCE/linux/koala-transfer" >"$EVIDENCE/linux/file.txt"

python3 "$SCRIPT_DIR/validate_w04a2a.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"

swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --filter KoalaTransferTests --no-parallel 2>&1 | tee "$EVIDENCE/KoalaTransferTests.txt"
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w04a2a.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w04a2a/pycache" python3 -m py_compile \
  "$SCRIPT_DIR/validate_w04a2a.py" "$SCRIPT_DIR/transfer_agent_harness.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
