#!/bin/bash
# L08D4: runs a macOS suite that needs no manager or VM (S03A) unchanged on
# Linux: the whole of scripts/test-SUITE.sh, in the pinned Swift image, as the
# host user (so its build and evidence under .artifacts are the user's), with
# scripts/l08-shims first on PATH (sw_vers, shasum, otool, ps, security, …).
# Recorded translations: the shims, listed in each one, and a suite's SUBST
# (OLD<TAB>NEW lines, below): then a copy of the script with those
# replacements runs, finding itself at /src/scripts; and a suite's
# HELPERS (FILE<TAB>OLD<TAB>NEW lines): a copy of scripts/FILE with that
# replacement, which the script's copy calls instead. The suite's own
# validator decides. Prints its output and exits with its status.
#
#   l08_run_host_suite.sh SUITE    (s03a, b01a1, s02a1, s02a3)
set -euo pipefail
SUITE="${1:?usage: l08_run_host_suite.sh SUITE}"
SUBST=""; HELPERS=""; WITH_GO=""
case "$SUITE" in
  s03a) ;;
  # L08G: S02A's fuzzing: Swift (ASan), Go (check-linux's pinned toolchain,
  # from the build volume) and the C helper (clang's ASan and UBSan).
  # The inventory step (the first) stops the script under set -e while
  # main's inventory is stale (#169); the run goes on to its campaigns, and
  # the validator still judges the inventory.
  # LeakSanitizer is off, as on macOS (whose ASan has no leak detection by
  # default): on Linux it reports, at exit, the harness's own corpus buffers
  # and static key, and fails every run; the campaigns' growth oracle stays.
  s02a1|s02a3) WITH_GO=1
    SUBST="$(printf '%s\t%s\n' \
      'python3 scripts/check_fuzz_inventory.py >"$E/inventory.txt" 2>&1; echo $? >"$E/inventory.exit"' \
      'set +e; python3 scripts/check_fuzz_inventory.py >"$E/inventory.txt" 2>&1; echo $? >"$E/inventory.exit"; set -e' \
      'ASAN_OPTIONS="quarantine_size_mb=16:thread_local_quarantine_size_kb=64"' \
      'ASAN_OPTIONS="quarantine_size_mb=16:thread_local_quarantine_size_kb=64:detect_leaks=0"')"
    # S02A3 runs its parallel campaigns through the ASan test bundle itself:
    # on macOS through Xcode's swiftpm-testing-helper with the ASan dylib
    # preloaded; on Linux the bundle is an executable with ASan linked in.
    if [ "$SUITE" = s02a3 ]; then
      SUBST="$SUBST
$(printf '%s\t%s\n' \
      'DEVELOPER="$(xcode-select -p)"' 'DEVELOPER=/usr  # L08G: Linux, no Xcode' \
      'export HELPER="$TOOLCHAIN/usr/libexec/swift/pm/swiftpm-testing-helper"' 'export HELPER="(the test bundle itself, L08G)"' \
      'export BUNDLE="$ROOT/.build-asan/arm64-apple-macosx/debug/KoalaPackageTests.xctest/Contents/MacOS/KoalaPackageTests"' \
      'export BUNDLE="$ROOT/.build-asan/x86_64-unknown-linux-gnu/debug/KoalaPackageTests.xctest"' \
      'export ASAN_RUNTIME="$(ls "$TOOLCHAIN"/usr/lib/clang/*/lib/darwin/libclang_rt.asan_osx_dynamic.dylib | head -1)"' \
      'export ASAN_RUNTIME="(linked into the test bundle, L08G)"' \
      '"$HELPER" --test-bundle-path "$BUNDLE" --filter '"'"'KoalaFuzzTests.campaign'"'"' "$BUNDLE" --testing-library swift-testing' \
      '"$BUNDLE" --testing-library swift-testing --filter '"'"'KoalaFuzzTests.campaign'"'"'')"
    fi ;;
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
VOLUME=(); [ -z "$WITH_GO" ] || VOLUME=(-v koala-linux-build:/build)
exec docker run --rm -v "$ROOT":/src "${VOLUME[@]}" -e SUITE="$SUITE" -e SUBST="$SUBST" -e HELPERS="$HELPERS" \
  -e WITH_GO="$WITH_GO" -e OWNER="$(id -u):$(id -g)" "$IMAGE" bash -c '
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
# The copy lives elsewhere: wherever the script finds itself ($(dirname -- "$0")),
# it is /src/scripts.
assert "$(dirname -- \"$0\")" in body, "the script does not find itself by $0"
body = body.replace("$(dirname -- \"$0\")", "/src/scripts")
print("substituted: $(dirname -- \"$0\") -> /src/scripts")
pairs = [tuple(l.split("\t", 1)) for l in os.environ["SUBST"].splitlines() if l]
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
GOENV=()
if [ -n "$WITH_GO" ]; then
  [ -x /build/go-1.26.2/go/bin/go ] || { echo "FAIL no pinned Go in the build volume: run scripts/check-linux.sh first"; exit 1; }
  # SWIFT_BACKTRACE: the Swift crash backtracer (on by default on Linux) held
  # the test output open after a deliberate crash, so swift-test never
  # returned; macOS records crashes through its own reporter. A crash is
  # still judged by its exit status and the ASan report.
  GOENV=(GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOCACHE=/build/go-cache GOMODCACHE=/build/go-mod
         ASAN_OPTIONS=detect_leaks=0 SWIFT_BACKTRACE=enable=no)
  PATH="/build/go-1.26.2/go/bin:$PATH"
fi
exec setpriv --reuid "${OWNER%:*}" --regid "${OWNER#*:}" --clear-groups \
  env "${GOENV[@]}" HOME=/tmp/host-home PATH="/src/scripts/l08-shims:$PATH" bash -c "git config --global --add safe.directory \"*\" && $SCRIPT"
'
