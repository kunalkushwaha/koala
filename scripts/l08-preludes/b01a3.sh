# L08D2: B01A3's setup on Linux, before its body (l08_run_suite.sh).
#   MODE          guide or template: the runner's profile argument (the Mac's
#                 KOALA_B01A3_MODE)
#   IMAGE, GUIDE, TAG, SERVICE, ACCOUNT, PRIV   as the setup made them
#   BROKER_BIN, STATE_ROOT, the registry pin removed (as the setup did), and
#   the setup's cleanup without its macOS steps
#   $RUN/koala-s03b-probe   the probe, built static for the host
#   Then the setup's own lines, from reading the guide page to the canary
#   (the commands, the model stand-in, CREATE, TEST_FLAGS, MODEL, ...), run
#   unchanged from scripts/test-b01a3.sh.
MODE="${PROFILE:-guide}"
IMAGE="${KOALA_B01A3_IMAGE:-docker.io/nousresearch/hermes-agent@sha256:444b42594e7f467425872fc35e077a227d377f0fe0726bc818706d62175fad8b}"
GUIDE="$ROOT/docs/user-guide/example-hermes.md"
TAG="${TOKEN:0:8}"; SERVICE=dev.koala.broker-credential.v1; ACCOUNT="b01a3-$TAG"
PRIV="$(mktemp -d /tmp/koala-b01a3-priv.XXXXXX)"; chmod 700 "$PRIV"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker"
MODEL_PID=""; CAPTURE_PID=""; CANARY_MADE=""
BROKER_BIN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["brokerHelper"])' "$RUN/manager.json")"
STATE_ROOT="$RUN/roots/state"
install -m 0755 /home/koala-test/fixtures/koala-s03b-probe "$RUN/koala-s03b-probe"
cleanup() {
  [[ -n "$CAPTURE_PID" ]] && kill "$CAPTURE_PID" >/dev/null 2>&1 || true
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    "$KOALA" --socket "$SOCK" credential rm "$ACCOUNT" >"$EVIDENCE/credential-rm.txt" 2>&1 || true
  fi
  cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
  [[ -n "$MODEL_PID" ]] && kill "$MODEL_PID" >/dev/null 2>&1 || true
  if [[ -n "$CANARY_MADE" ]]; then
    security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    echo "present" >"$EVIDENCE/keychain-after.txt"; echo "B01A3: CREDENTIAL REMAINS ($ACCOUNT)" >&2
  else
    echo "absent" >"$EVIDENCE/keychain-after.txt"
  fi
}
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$IMAGE" >"$EVIDENCE/image-reference.txt"
echo "$MODE" >"$EVIDENCE/mode.txt"
# The setup's own lines, unchanged.
awk '/^cp "\$GUIDE" "\$EVIDENCE\/example-hermes.md"$/ {on=1} on {print} /^chmod 600 "\$PRIV\/canary"$/ {exit}' \
  "$SCRIPT_DIR/test-b01a3.sh" >"$RUN/setup-lines.sh"
# Both ends must be there: a setup that moved them would run nothing here.
head -1 "$RUN/setup-lines.sh" | grep -qx 'cp "$GUIDE" "$EVIDENCE/example-hermes.md"' \
  && tail -1 "$RUN/setup-lines.sh" | grep -qx 'chmod 600 "$PRIV/canary"' \
  || { echo "B01A3 prelude: the setup's lines were not found in test-b01a3.sh" >&2; exit 1; }
. "$RUN/setup-lines.sh"
python3 - "$RUN/manager.json" <<'PYC'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYC
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
