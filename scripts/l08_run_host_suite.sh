#!/bin/bash
# L08D4: runs a macOS suite that needs no manager or VM (S03A) unchanged on
# Linux: the whole of scripts/test-SUITE.sh, in the pinned Swift image, as the
# host user (so its build and evidence under .artifacts are the user's), with
# scripts/l08-shims first on PATH (sw_vers, shasum, otool, ps, security, …).
# Recorded translations: the shims, listed in each one; the suite's own
# validator decides. Prints its output and exits with its status.
#
#   l08_run_host_suite.sh SUITE    (s03a)
set -euo pipefail
SUITE="${1:?usage: l08_run_host_suite.sh SUITE}"
case "$SUITE" in
  s03a) ;;
  *) echo "unknown suite: $SUITE" >&2; exit 2 ;;
esac
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
[ -f "$ROOT/scripts/test-$SUITE.sh" ] || { echo "FAIL no scripts/test-$SUITE.sh"; exit 1; }
exec docker run --rm -v "$ROOT":/src -e SUITE="$SUITE" -e OWNER="$(id -u):$(id -g)" "$IMAGE" bash -c '
set -euo pipefail
apt-get update -qq && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev \
  zlib1g-dev python3 procps lsof uuid-runtime >/dev/null 2>&1
groupadd -g "${OWNER#*:}" host 2>/dev/null || true
useradd -u "${OWNER%:*}" -g "${OWNER#*:}" -M -d /tmp/host-home host 2>/dev/null || true
install -d -o "${OWNER%:*}" -g "${OWNER#*:}" -m 700 /tmp/host-home
exec setpriv --reuid "${OWNER%:*}" --regid "${OWNER#*:}" --clear-groups \
  env HOME=/tmp/host-home PATH="/src/scripts/l08-shims:$PATH" bash -c "git config --global --add safe.directory \"*\" && /src/scripts/test-$SUITE.sh"
'
