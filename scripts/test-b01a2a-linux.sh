#!/bin/bash
# L08D3: B01A2A (scripts/test-b01a2a.sh) on Linux, in the pinned Swift image
# as check-linux runs: the same Go suite and broker race run, the same Swift
# --filter, F10 unchanged, and the helper probe as BrokerChannelHelperTests
# (the production koala-net under Linux's confinement, writing the probe's
# helper-probe.json). The suite's own validator, read from test-b01a2a.sh,
# decides. Recorded differences (docs/tasks/L08D3.md): sandbox_check is
# isConfinedChild; the broker channel is a sequenced-packet pair; there is no
# KoalaNet.app or entitlement dump; toolchain.txt has uname -a for sw_vers.
#
#   test-b01a2a-linux.sh    (after scripts/check-linux.sh has filled the
#                           build volume: its pinned Go toolchain)
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
UV_VERSION=0.12.24
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE=".artifacts/b01a2a-linux/evidence/$STAMP"
mkdir -p "$ROOT/$EVIDENCE"
echo "evidence: $ROOT/$EVIDENCE"
docker run --rm -v "$ROOT":/src -v koala-linux-build:/build -e EVIDENCE="/src/$EVIDENCE" -e UV_VERSION="$UV_VERSION" \
  "$IMAGE" bash -c '
set -euo pipefail
apt-get update -qq && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev \
  zlib1g-dev libsecret-1-0 lsof uuid-runtime python3-venv >/dev/null 2>&1
GO=/build/go-1.26.2/go/bin/go
[ -x "$GO" ] || { echo "FAIL no pinned Go in the build volume: run scripts/check-linux.sh first"; exit 1; }
OWNER="$(stat -c %u:%g /src)"
# The host user owns the evidence and the F10 environment, as on the Mac.
AS_OWNER=(setpriv --reuid "${OWNER%:*}" --regid "${OWNER#*:}" --clear-groups env HOME=/tmp)
cd /src && export TMPDIR=/build/tmp && mkdir -p "$TMPDIR" && chmod 1777 "$TMPDIR"
git config --global --add safe.directory "*"
{ uname -a; swift --version 2>&1 | head -1; $GO version; git -C /src rev-parse HEAD; echo "status:"
  git -C /src status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
export GOFLAGS=-mod=readonly GOCACHE=/build/go-cache GOMODCACHE=/build/go-mod GOTOOLCHAIN=local

# 1. The Go suite and the broker race run (test-b01a2a.sh, unchanged commands).
$GO -C /src/NetworkHelper test ./... -count=1 >"$EVIDENCE/go-test.txt" 2>&1 && echo "go test: ok" \
  || { echo "go test: FAIL"; tail -20 "$EVIDENCE/go-test.txt"; exit 1; }
# -race needs cgo, which Go turns off without gcc; the image has clang.
CGO_ENABLED=1 CC=clang $GO -C /src/NetworkHelper test ./internal/session/ -run Broker -race -count=3 >"$EVIDENCE/go-race.txt" 2>&1 \
  && echo "go race (broker): ok" || { echo "go race: FAIL"; exit 1; }

# 2. The Swift broker-grant tests: the same filter, built into the build
# volume and run as the unprivileged user, as check-linux does.
swift build --build-path /build >/dev/null && swift build --build-tests --build-path /build >/dev/null
$GO -C /src/NetworkHelper build -trimpath -buildvcs=false -o /build/b01a2a-koala-net ./cmd/koala-net
id koala-test >/dev/null 2>&1 || useradd --create-home koala-test
chmod -R a+rwX /build
install -o koala-test -g koala-test -m 0700 /build/b01a2a-koala-net /home/koala-test/koala-net
TEST="swift test --skip-build --no-parallel --build-path /build"
su koala-test -c "umask 022 && cd /src && HOME=/home/koala-test TMPDIR=/build/tmp $TEST \
  --filter \"brokerGrant|brokerAlias|noBrokers|compilerRefusesDuplicate|inspectShowsBroker|brokerFixture\"" \
  >"$EVIDENCE/swift-test.txt" 2>&1 || true
grep -E "Test run with" "$EVIDENCE/swift-test.txt" | tail -1
grep -q "passed after" "$EVIDENCE/swift-test.txt" && ! grep -q "✘" "$EVIDENCE/swift-test.txt" \
  || { echo "swift broker tests: FAIL"; exit 1; }

# 3. F10, unchanged, with a pinned uv and the L08 shasum shim.
python3 -m venv /build/uv-$UV_VERSION && /build/uv-$UV_VERSION/bin/pip install -q "uv==$UV_VERSION"
"${AS_OWNER[@]}" PATH="/build/uv-$UV_VERSION/bin:/src/scripts/l08-shims:$PATH" bash -c "
  /src/scripts/prepare-f10.sh >\"$EVIDENCE/f10-prepare.txt\" 2>&1 &&
  /src/scripts/test-f10.sh >\"$EVIDENCE/f10.txt\" 2>&1" && grep -E "passed" "$EVIDENCE/f10.txt" \
  && F10=PASS || { F10=FAIL; tail -3 "$EVIDENCE/f10.txt"; }

# 4. The helper probe, Linux form (BrokerChannelHelperTests).
rm -rf /build/tmp/b01a2a-probe
su koala-test -c "umask 022 && cd /src && HOME=/home/koala-test TMPDIR=/build/tmp \
  KOALA_NET_HELPER=/home/koala-test/koala-net B01A2A_PROBE_OUT=/build/tmp/b01a2a-probe $TEST \
  --filter BrokerChannelHelperTests" >"$EVIDENCE/probe-test.txt" 2>&1 || true
cp /build/tmp/b01a2a-probe/* "$EVIDENCE/" 2>/dev/null || true
{ grep -E "^(brokers|no brokers)" "$EVIDENCE/probe-test.txt" || true; } | tee "$EVIDENCE/helper-probe.txt"
chown -R "$OWNER" "$EVIDENCE"
# The suite'"'"'s own validator, read from test-b01a2a.sh and run unchanged.
awk "/^python3 - \"\\\$EVIDENCE\/helper-probe.json\" <<.PY. \| tee/ {on=1; next} on && /^PY\$/ {exit} on {print}" \
  /src/scripts/test-b01a2a.sh >/build/tmp/b01a2a-validator.py
[ -s /build/tmp/b01a2a-validator.py ] || { echo "FAIL the validator was not found in test-b01a2a.sh"; exit 1; }
"${AS_OWNER[@]}" python3 /build/tmp/b01a2a-validator.py "$EVIDENCE/helper-probe.json" | tee "$EVIDENCE/validation.txt"
# One line per part (go, race and swift stopped the run above if they failed).
grep -q "Test run with .* passed" "$EVIDENCE/probe-test.txt" && PROBE=PASS || PROBE=FAIL
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt" && VALIDATOR=PASS || VALIDATOR=FAIL
failed=$(printf "%s\n" "$F10" "$PROBE" "$VALIDATOR" | grep -c FAIL || true)
{ echo "PASS the Go suite"; echo "PASS the broker race run"; echo "PASS the Swift broker-grant filter"
  echo "$F10 F10 (scripts/test-f10.sh)"; echo "$PROBE BrokerChannelHelperTests (four cases)"
  echo "$VALIDATOR the suite'"'"'s validator on helper-probe.json"
  echo "RESULT $((6 - failed)) passed, $failed failed"; } | tee "$EVIDENCE/summary.txt"
chown -R "$OWNER" "$EVIDENCE"
[ "$failed" = 0 ]
'
