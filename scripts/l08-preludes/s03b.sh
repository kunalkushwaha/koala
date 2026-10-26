# L08D5: S03B's setup on Linux, before its body (l08_run_suite.sh).
#   PRIV, KEYCHAIN       the private directory and its file keychain (L08D4)
#   BBIN                 koala-broker-example and koala-broker-fixture, the
#                        Linux builds the runner put in ~/fixtures
#   $RUN/koala-s03b-probe   the guest probe, built static for the host
#   the process IDs, started-epoch.txt, the evidence directories, and the
#   setup's cleanup without its launchd steps (it writes keychain-after.txt)
PRIV="$(mktemp -d /tmp/koala-s03b-priv.XXXXXX)"; chmod 700 "$PRIV"
KEYCHAIN="$PRIV/s03b.keychain-db"
BBIN=/home/koala-test/fixtures
UPSTREAM_PID=""; BROKER_PID=""; DECOY_PID=""; CAPTURE_PID=""
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker"
install -m 0755 /home/koala-test/fixtures/koala-s03b-probe "$RUN/koala-s03b-probe"
cleanup() {
  [[ -n "$CAPTURE_PID" ]] && kill "$CAPTURE_PID" >/dev/null 2>&1 || true
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
  fi
  for pid in "$BROKER_PID" "$UPSTREAM_PID" "$DECOY_PID"; do
    [[ -n "$pid" ]] && kill "$pid" >/dev/null 2>&1 || true
  done
  pkill -f -- "$RUN/broker.json" >/dev/null 2>&1 || true
  if [[ -e "$KEYCHAIN" ]]; then
    "$BBIN/koala-broker-fixture" keychain-delete "$KEYCHAIN" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  { [[ -e "$KEYCHAIN" ]] && echo "keychain present" || echo "keychain absent"; security list-keychains; } \
    >"$EVIDENCE/keychain-after.txt" 2>&1 || true
  rm -rf "$PRIV"
}
date +%s >"$EVIDENCE/started-epoch.txt"
