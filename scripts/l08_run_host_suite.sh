#!/bin/bash
# L08D4: runs a macOS suite that needs no manager or VM (S03A) unchanged on
# Linux: the whole of scripts/test-SUITE.sh, in the pinned Swift image, as the
# host user (so its build and evidence under .artifacts are the user's), with
# scripts/l08-shims first on PATH (sw_vers, shasum, otool, ps, security, …).
# Recorded translations: the shims, listed in each one, and a suite's SUBST
# (OLD<TAB>NEW lines, below): then a copy of the script with those
# replacements runs, its SCRIPT_DIR fixed to /src/scripts; and a suite's
# HELPERS (FILE<TAB>OLD<TAB>NEW lines): a copy of scripts/FILE with that
# replacement, which the script's copy calls instead. The suite's own
# validator decides. Prints its output and exits with its status.
#
#   l08_run_host_suite.sh SUITE    (s03a, b01a1)
set -euo pipefail
SUITE="${1:?usage: l08_run_host_suite.sh SUITE}"
SUBST=""; HELPERS=""
case "$SUITE" in
  s03a) ;;
  # L08D6: the broker starts confined, through koala-broker-host-test (its
  # credentials imported into the broker's own store); the build adds it.
  b01a1) SUBST="$(printf '%s\t%s\n' \
      'for product in koala-broker koala-broker-fixture; do' \
      'for product in koala-broker koala-broker-fixture koala-broker-host-test; do' \
      'b01a1_driver.py" "$BIN/koala-broker" ' 'b01a1_driver.py" "$BIN/koala-broker-host-test" ')"
    # The driver stands in for koala-net: its per-VM channel is the type
    # koala-net and the supervisor use on Linux (L01A: a datagram pair never
    # reports the peer's close), as on the Mac it is theirs; and its "koala-net
    # gone" is a shutdown before the close, as a process's exit ends the
    # socket (on Linux a close() does not end a socket another thread is
    # blocked reading, as the driver's ack reader is).
    HELPERS="$(printf '%s\t%s\t%s\n' \
      b01a1_driver.py 'socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)' 'socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)' \
      b01a1_driver.py 'A.net.close()' 'A.net.shutdown(socket.SHUT_RDWR); A.net.close()')" ;;
  *) echo "unknown suite: $SUITE" >&2; exit 2 ;;
esac
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
[ -f "$ROOT/scripts/test-$SUITE.sh" ] || { echo "FAIL no scripts/test-$SUITE.sh"; exit 1; }
exec docker run --rm -v "$ROOT":/src -e SUITE="$SUITE" -e SUBST="$SUBST" -e HELPERS="$HELPERS" -e OWNER="$(id -u):$(id -g)" "$IMAGE" bash -c '
set -euo pipefail
apt-get update -qq && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev \
  zlib1g-dev python3 procps lsof uuid-runtime >/dev/null 2>&1
groupadd -g "${OWNER#*:}" host 2>/dev/null || true
useradd -u "${OWNER%:*}" -g "${OWNER#*:}" -M -d /tmp/host-home host 2>/dev/null || true
install -d -o "${OWNER%:*}" -g "${OWNER#*:}" -m 700 /tmp/host-home
SCRIPT=/src/scripts/test-$SUITE.sh
if [ -n "$SUBST" ]; then
  SCRIPT=/tmp/host-home/test-$SUITE.sh
  python3 - "/src/scripts/test-$SUITE.sh" "$SCRIPT" <<"PY"
import os, sys
body = open(sys.argv[1]).read()
line = "SCRIPT_DIR=\"$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd)\""
pairs = [("".join(line), "SCRIPT_DIR=/src/scripts")] + [tuple(l.split("\t", 1)) for l in os.environ["SUBST"].splitlines() if l]
helpers = {}
for name, old, new in [l.split("\t") for l in os.environ["HELPERS"].splitlines() if l]:
    text = helpers.get(name) or open("/src/scripts/" + name).read()
    assert text.count(old) == 1, f"{name}: substitution not found once: {old}"
    helpers[name] = text.replace(old, new)
    print(f"substituted in {name}: {old} -> {new}")
for name, text in helpers.items():
    open("/tmp/host-home/" + name, "w").write(text)
    pairs.append(("\"$SCRIPT_DIR/" + name + "\"", "\"/tmp/host-home/" + name + "\""))
for old, new in pairs:
    assert body.count(old) == 1, f"substitution not found once: {old}"
    body = body.replace(old, new)
    print(f"substituted: {old} -> {new}")
open(sys.argv[2], "w").write(body)
PY
  chown "$OWNER" "$SCRIPT"; chmod 700 "$SCRIPT"
fi
exec setpriv --reuid "${OWNER%:*}" --regid "${OWNER#*:}" --clear-groups \
  env HOME=/tmp/host-home PATH="/src/scripts/l08-shims:$PATH" bash -c "git config --global --add safe.directory \"*\" && $SCRIPT"
'
