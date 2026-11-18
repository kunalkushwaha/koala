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
# curl fetches the pinned Go toolchain that builds koala-net (L04B3).
command -v curl >/dev/null || MISSING+=(curl ca-certificates)
# L06D2: libsecret for every run (the main run then tests a host with the
# library but no session bus), GNOME Keyring and a bus for the keyring phase.
[ -e /usr/lib/x86_64-linux-gnu/libsecret-1.so.0 ] || [ -e /usr/lib/aarch64-linux-gnu/libsecret-1.so.0 ] \
  || MISSING+=(libsecret-1-0)
command -v gnome-keyring-daemon >/dev/null || MISSING+=(gnome-keyring)
command -v dbus-run-session >/dev/null || MISSING+=(dbus-daemon)
command -v dbus-send >/dev/null || MISSING+=(dbus-bin)
if [ "${#MISSING[@]}" -gt 0 ]; then
  [ "$(id -u)" = 0 ] || { echo "check-linux: install ${MISSING[*]}" >&2; exit 1; }
  apt-get update -qq && apt-get install -y -qq "${MISSING[@]}" >/dev/null
fi

cd "$ROOT"
# SwiftPM keeps its build lock in TMPDIR; one shared by the build (perhaps as
# root) and the unprivileged test run.
export TMPDIR="$BUILD/tmp"
mkdir -p "$TMPDIR" && chmod 1777 "$TMPDIR"
# L07G4: the build volume's package checkouts belong to the test user after
# a run (below), and git refuses a repository another user owns when the
# pin moves; this throwaway container trusts them.
[ "$(id -u)" = 0 ] && git config --global --add safe.directory '*'
# #485 N2: the Swift public suffix table is koala-net's.
python3 scripts/generate-publicsuffix-swift.py --check
swift build --build-path "$BUILD"
swift build --build-tests --build-path "$BUILD"

# L04B3: koala-net, for the network helper's confinement tests
# (KoalaNetworkTests' NetworkHelperConfinementTests): built static with the Go
# toolchain go.mod names, fetched once into the build directory and checked
# against go.dev's published SHA-256.
GO_VERSION=1.26.2
GO_SHA256=990e6b4bbba816dc3ee129eaeaf4b42f17c2800b88a2166c265ac1a200262282  # go1.26.2.linux-amd64.tar.gz
GO_ROOT="$BUILD/go-$GO_VERSION"
if [ "$(uname -m)" = x86_64 ] && [ ! -x "$GO_ROOT/go/bin/go" ]; then
  mkdir -p "$GO_ROOT"
  curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" -o "$GO_ROOT/go.tar.gz"
  echo "$GO_SHA256  $GO_ROOT/go.tar.gz" | sha256sum -c --quiet -
  tar -xzf "$GO_ROOT/go.tar.gz" -C "$GO_ROOT" && rm "$GO_ROOT/go.tar.gz"
fi
NET_HELPER=""
if [ -x "$GO_ROOT/go/bin/go" ]; then
  (cd "$ROOT/NetworkHelper" && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE="$BUILD/go-cache" \
    GOMODCACHE="$BUILD/go-mod" "$GO_ROOT/go/bin/go" build -trimpath -buildvcs=false -o "$BUILD/koala-net" ./cmd/koala-net)
  NET_HELPER="$BUILD/koala-net"
fi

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
  # The provider refuses a helper the user does not own or others can write
  # (as it must): the test user gets its own copy.
  if [ -n "$NET_HELPER" ]; then
    install -o koala-test -g koala-test -m 0700 "$NET_HELPER" /home/koala-test/koala-net
    NET_HELPER=/home/koala-test/koala-net
  fi
  # Likewise the broker supervisor runs only a koala-broker its user owns
  # (BrokerConfinementTests find it beside the test binary). Found in L06A: a
  # root build left it root-owned and the two tests failed.
  BROKER="$(readlink -f "$BUILD/debug/koala-broker")"
  chown koala-test:koala-test "$BROKER" && chmod 0755 "$BROKER"
  su koala-test -c "umask 022 && cd '$ROOT' && HOME=/home/koala-test TMPDIR='$TMPDIR' KOALA_NET_HELPER='$NET_HELPER' ${TEST[*]}" | tee "$LOG"
else
  umask 022
  KOALA_NET_HELPER="$NET_HELPER" "${TEST[@]}" | tee "$LOG"
fi
# L06D2: the Secret Service tests, against a real GNOME Keyring in a private
# session bus. The main run above has no bus and tests the refusals.
KEYRING_TEST=(env KOALA_SECRET_SERVICE=1 "$ROOT/scripts/with-test-keyring.sh" "${TEST[@]}" --filter SecretServiceKeyringTests)
# The locked-keyring test locks the login collection, so it gets a session
# of its own, after the others.
LOCKED_TEST=(env KOALA_SECRET_SERVICE_LOCKED=1 "$ROOT/scripts/with-test-keyring.sh" "${TEST[@]}"
             --filter aLockedKeyringIsRefusedNotReadAsMissing)
# L06E: logind's sleep signal on the same kind of private bus.
BUS_TEST=(env KOALA_TEST_BUS=1 "$ROOT/scripts/with-test-keyring.sh" "${TEST[@]}"
          --filter logindSleepAndWakeMakeTheViewUncertainAndRescan)
echo "check-linux: D-Bus tests (GNOME Keyring and logind's signal in a private session)"
for run in "${KEYRING_TEST[*]}" "${LOCKED_TEST[*]}" "${BUS_TEST[*]}"; do
  if [ "$(id -u)" = 0 ]; then
    su koala-test -c "umask 022 && cd '$ROOT' && HOME=/home/koala-test TMPDIR='$TMPDIR' $run"
  else
    bash -c "$run"
  fi
done

# L19A: NetworkHelper's Go tests (koala-net, its vhost-user device, the
# policy session), with the pinned toolchain that builds koala-net, as the
# unprivileged test user. Before L19A nothing on Linux ran them.
if [ -x "$GO_ROOT/go/bin/go" ]; then
  echo "check-linux: Go tests (NetworkHelper)"
  GO_TEST="cd '$ROOT/NetworkHelper' && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE='$BUILD/go-cache' \
GOMODCACHE='$BUILD/go-mod' '$GO_ROOT/go/bin/go' test -count=1 ./..."
  if [ "$(id -u)" = 0 ]; then
    su koala-test -c "umask 022 && HOME=/home/koala-test TMPDIR='$TMPDIR' $GO_TEST"
  else
    bash -c "$GO_TEST"
  fi
fi

# The D-Bus tests are skipped in the main run and ran just above.
SKIPPED=$(grep -E 'Test .* skipped: ' "$LOG" | grep -cvE 'KOALA_SECRET_SERVICE(_LOCKED)?=1|KOALA_TEST_BUS=1' || true)
if [ "$SKIPPED" -gt 0 ]; then
  echo "check-linux: $SKIPPED tests skipped for a missing host capability:"
  grep -E 'Test .* skipped: ' "$LOG" | grep -vE 'KOALA_SECRET_SERVICE(_LOCKED)?=1|KOALA_TEST_BUS=1' | sed 's/^/check-linux:   /'
fi
echo "check-linux: passed"
