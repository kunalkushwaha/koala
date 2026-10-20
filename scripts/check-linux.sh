#!/bin/bash
# L01A (ADR 0006): build the ported Swift targets and run their unit tests on
# Linux. Build and unit tests only: this is no evidence of VM behavior.
set -euo pipefail

echo "check-linux: build and unit tests only - no VM evidence"
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BUILD="${KOALA_LINUX_BUILD:-$ROOT/.build-linux}"
[ "$(uname -s)" = Linux ] || { echo "check-linux: requires Linux" >&2; exit 1; }

# libsqlite3-dev for KoalaCore; zlib1g-dev for KoalaImage (L01B2); the others
# for containerization's ContainerizationArchive (L01B1), as its own Linux CI
# installs them.
PACKAGES=(libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev)
HEADERS=(sqlite3.h archive.h bzlib.h lzma.h openssl/ssl.h zlib.h)
MISSING=()
for i in "${!HEADERS[@]}"; do
  [ -e "/usr/include/${HEADERS[$i]}" ] || MISSING+=("${PACKAGES[$i]}")
done
# python3 runs a test stand-in (KoalaNetworkTests' broker, L01B4); cc builds
# the audited transfer helper a test uses (KoalaTransferTests, L01C2).
command -v python3 >/dev/null || MISSING+=(python3)
command -v cc >/dev/null || MISSING+=(gcc)
if [ "${#MISSING[@]}" -gt 0 ]; then
  [ "$(id -u)" = 0 ] || { echo "check-linux: install ${MISSING[*]}" >&2; exit 1; }
  apt-get update -qq && apt-get install -y -qq "${MISSING[@]}" >/dev/null
fi

cd "$ROOT"
# SwiftPM keeps its build lock in TMPDIR; one shared by the build (perhaps as
# root) and the unprivileged test run.
export TMPDIR="$BUILD/tmp"
mkdir -p "$TMPDIR" && chmod 1777 "$TMPDIR"
swift build --build-path "$BUILD"
swift build --build-tests --build-path "$BUILD"

# The tests check permission refusals that root bypasses, so they run as an
# unprivileged user, with macOS's default umask (022; Ubuntu's user default is
# 002, which makes new directories group-writable and fails share checks).
# They run serially: many are synchronous and block a cooperative-pool thread
# while the server they call needs one, and on a 4-CPU host (the pool's width)
# parallel runs starve it. A test may be skipped only for a missing host
# capability, with its reason; every skip is listed at the end (L01C2).
TEST=(swift test --skip-build --no-parallel --build-path "$BUILD")
LOG="$TMPDIR/check-linux-tests.log"
if [ "$(id -u)" = 0 ]; then
  id koala-test >/dev/null 2>&1 || useradd --create-home koala-test
  chmod -R a+rwX "$BUILD"
  su koala-test -c "umask 022 && cd '$ROOT' && HOME=/home/koala-test TMPDIR='$TMPDIR' ${TEST[*]}" | tee "$LOG"
else
  umask 022
  "${TEST[@]}" | tee "$LOG"
fi
SKIPPED=$(grep -cE 'Test .* skipped: ' "$LOG" || true)
if [ "$SKIPPED" -gt 0 ]; then
  echo "check-linux: $SKIPPED tests skipped for a missing host capability:"
  grep -E 'Test .* skipped: ' "$LOG" | sed 's/^/check-linux:   /'
fi
echo "check-linux: passed"
