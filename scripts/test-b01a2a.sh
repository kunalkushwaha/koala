#!/bin/bash
# B01A2a: the broker grant's data path without a VM. Runs the Go suite (policy,
# contract and the koala-net broker channel), the Swift broker-grant tests
# (parser, compiler, activation, inspect), the F10 contract validation, and the
# production koala-net binary App-Sandboxed in KoalaNet.app with and without a
# broker channel on FD 5. The real-VM relay is B01A2b's journey.
#
#   test-b01a2a.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/b01a2a/evidence/$STAMP"
RUN="$(mktemp -d /tmp/kb2a.XXXXXX)"
mkdir -p "$EVIDENCE"
trap 'rm -rf "$RUN"' EXIT
export GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod"
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
echo "evidence: $EVIDENCE"

go -C "$ROOT/NetworkHelper" test ./... -count=1 >"$EVIDENCE/go-test.txt" 2>&1 && echo "go test: ok" || { echo "go test: FAIL"; tail -20 "$EVIDENCE/go-test.txt"; exit 1; }
go -C "$ROOT/NetworkHelper" test ./internal/session/ -run Broker -race -count=3 >"$EVIDENCE/go-race.txt" 2>&1 \
  && echo "go race (broker): ok" || { echo "go race: FAIL"; exit 1; }
swift test --package-path "$ROOT" --filter "brokerGrant|brokerAlias|noBrokers|compilerRefusesDuplicate|inspectShowsBroker|brokerFixture" \
  >"$EVIDENCE/swift-test.txt" 2>&1
grep -E "Test run with" "$EVIDENCE/swift-test.txt" | tail -1
grep -q "passed after" "$EVIDENCE/swift-test.txt" || { echo "swift broker tests: FAIL"; exit 1; }
"$SCRIPT_DIR/test-f10.sh" >"$EVIDENCE/f10.txt" 2>&1 && grep -E "passed" "$EVIDENCE/f10.txt" || { echo "F10: FAIL"; exit 1; }

go -C "$ROOT/NetworkHelper" build -trimpath -o "$RUN/koala-net" ./cmd/koala-net
bash "$SCRIPT_DIR/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
codesign -d --entitlements :- "$RUN/KoalaNet.app" >"$EVIDENCE/koala-net-entitlements.plist" 2>/dev/null
python3 "$SCRIPT_DIR/b01a2a_helper_probe.py" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$EVIDENCE" | tee "$EVIDENCE/helper-probe.txt"
python3 - "$EVIDENCE/helper-probe.json" <<'PY' | tee "$EVIDENCE/validation.txt"
import json, sys
r = {x["case"]: x for x in json.load(open(sys.argv[1]))}
checks = [
    (r["brokers + FD 5"]["firstEvent"] == "ready" and r["brokers + FD 5"]["sandboxed"] == 1 and not r["brokers + FD 5"]["crashed"],
     "brokers with an inherited datagram FD 5: ready, App-Sandboxed"),
    (r["brokers, FD 5 missing"]["firstEvent"] == "closed" and r["brokers, FD 5 missing"]["exit"] == "exit=1"
     and not r["brokers, FD 5 missing"]["crashed"], "brokers without FD 5: a closed start failure, no crash"),
    (r["no brokers (unchanged path)"]["firstEvent"] == "ready" and r["no brokers (unchanged path)"]["sandboxed"] == 1,
     "no brokers: unchanged, ready"),
]
for ok, label in checks:
    print(("PASS " if ok else "FAIL ") + label)
print("RESULT:", "PASS" if all(ok for ok, _ in checks) else "FAIL")
PY
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
