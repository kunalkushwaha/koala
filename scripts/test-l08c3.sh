#!/bin/bash
# L08C3: S01A2, S01B1 and S01C1 on Linux. Each macOS script is a whole run
# (Go tests, the helper built, koala-network-fixture's modes, a validator),
# with no body for l08_run_suite.sh, so this runs the same steps here:
#   1. in the pinned Go image: go vet, every Go test (S01B1), the route tests
#      (S01C1), and koala-net built static;
#   2. in the pinned Swift image, with the Linux build volume (where
#      check-linux built koala-network-fixture):
#      - S01A2: `compiled`, then validate_s01a2.py;
#      - S01B1: `published` and its rebind check, `compiled`, then
#        validate_s01b1.py;
#      - S01C1: `routes-snapshot` between two reads of the kernel table, and
#        `routes` with real helpers, then validate_s01c1_linux.py (the same
#        checks; the table read with `ip`, not netstat and ifconfig);
#      - the F10 contract check (generate-f10-contracts.py --check).
# Prints one PASS or FAIL line per suite, then RESULT.
#   scripts/test-l08c3.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SWIFT_IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"
GO_IMAGE="golang@sha256:47ce5636e9936b2c5cbf708925578ef386b4f8872aec74a67bd13a627d242b19"
OUT="$ROOT/.artifacts/l08c3/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT/s01a2" "$OUT/s01b1" "$OUT/s01c1" "$OUT/bin"
echo "evidence: $OUT"

docker run --rm -v "$ROOT":/src:ro -v "$OUT":/out -e GOFLAGS=-mod=readonly -e CGO_ENABLED=0 "$GO_IMAGE" bash -c '
  apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq lsof >/dev/null 2>&1  # a helper test reads lsof
  cd /src/NetworkHelper
  go vet ./... >/out/s01b1/go-vet.txt 2>&1; echo "vet exit $?" >>/out/s01b1/go-vet.txt
  go test -count=1 -v ./... >/out/s01b1/go-test.txt 2>&1
  grep -E "^(ok|FAIL|---)" /out/s01b1/go-test.txt >/out/s01b1/go-test-summary.txt
  go test -count=1 -v -run "TestRouteTransitions|TestRouteUncertainty|TestResumeFailsClosed" \
    ./internal/session ./internal/policy >/out/s01c1/go-route-tests.txt 2>&1
  grep -E "^(ok|FAIL|--- )" /out/s01c1/go-route-tests.txt >/out/s01c1/go-route-tests-summary.txt
  go build -buildvcs=false -trimpath -ldflags "-s -w" -o /out/bin/koala-net ./cmd/koala-net
  chown -R '"$(id -u):$(id -g)"' /out' >"$OUT/go.log" 2>&1

docker run --rm --privileged -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out "$SWIFT_IMAGE" bash -c '
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev lsof iproute2 procps python3 >/dev/null 2>&1
  # The provider runs only a helper this user owns (DedicatedNetworkSessionProvider).
  F=/build/debug/koala-network-fixture; install -m 0755 /out/bin/koala-net /usr/local/bin/koala-net
  NET=/usr/local/bin/koala-net; W=$(mktemp -d)
  # S01A2
  $F compiled $NET $W/a2 >/out/s01a2/report.json 2>/out/s01a2/fixture.stderr
  python3 /src/scripts/validate_s01a2.py /out/s01a2 >/out/s01a2/validator.stdout 2>&1; echo "exit $?" >>/out/s01a2/validator.stdout
  # S01B1
  $F published $NET $W/published >/out/s01b1/published.json 2>/out/s01b1/published.stderr
  cp -R $W/published/diagnostics /out/s01b1/helper-diagnostics 2>/dev/null
  python3 - /out/s01b1/published.json >/out/s01b1/rebind.json <<"PY"
import json, socket, sys
report = json.load(open(sys.argv[1]))
results = []
for entry in report["published"] + [{"protocol": "tcp", "hostAddress": "127.0.0.1",
                                      "hostPort": report["collision"]["freePort"], "label": "collision-free"}]:
    family = socket.AF_INET6 if ":" in entry["hostAddress"] else socket.AF_INET
    kind = socket.SOCK_STREAM if entry["protocol"] == "tcp" else socket.SOCK_DGRAM
    s = socket.socket(family, kind)
    try:
        s.bind((entry["hostAddress"], entry["hostPort"]))
        ok = True
    except OSError as error:
        ok = str(error)
    s.close()
    results.append({**entry, "rebound": ok})
json.dump(results, sys.stdout, indent=2)
PY
  $F compiled $NET $W/compiled >/out/s01b1/compiled.json 2>/out/s01b1/compiled.stderr
  python3 /src/scripts/validate_s01b1.py /out/s01b1 >/out/s01b1/validator.stdout 2>&1; echo "exit $?" >>/out/s01b1/validator.stdout
  # S01C1
  ip -4 route show table all >/out/s01c1/ip-route-before.txt; ip -o -4 addr show >/out/s01c1/ip-addr-before.txt
  $F routes-snapshot >/out/s01c1/routes-snapshot.json 2>/out/s01c1/snapshot.stderr
  ip -4 route show table all >/out/s01c1/ip-route-after.txt; ip -o -4 addr show >/out/s01c1/ip-addr-after.txt
  $F routes $NET $W/routes >/out/s01c1/routes.json 2>/out/s01c1/routes.stderr
  pgrep -f -- "$NET --production" >/out/s01c1/helpers-after.txt || true
  python3 /src/scripts/validate_s01c1_linux.py /out/s01c1 >/out/s01c1/validator.stdout 2>&1; echo "exit $?" >>/out/s01c1/validator.stdout
  python3 /src/scripts/generate-f10-contracts.py --check >/out/contract-check.txt 2>&1; echo "exit $?" >>/out/contract-check.txt
  uname -a >/out/uname.txt
  chown -R '"$(id -u):$(id -g)"' /out' >"$OUT/swift.log" 2>&1

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
for suite in s01a2 s01b1 s01c1; do
  v="$OUT/$suite/validator.stdout"
  grep -q "^exit 0$" "$v" 2>/dev/null && check "$suite: $(grep -m1 'validation passed' "$v")" ok \
    || check "$suite" no "$(grep -v '^exit' "$v" 2>/dev/null | tail -2 | tr '\n' ' ')"
done
grep -q "^exit 0$" "$OUT/contract-check.txt" && check "the F10 contracts are current" ok \
  || check "the F10 contracts" no "$(head -3 "$OUT/contract-check.txt" | tr '\n' ' ')"
grep -q "^vet exit 0$" "$OUT/s01b1/go-vet.txt" && check "go vet" ok || check "go vet" no "$(tail -3 "$OUT/s01b1/go-vet.txt" | tr '\n' ' ')"
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
