# L08D1: B01A2B's setup on Linux, before its body (l08_run_suite.sh).
#   TAG, SERVICE, ACCOUNT, PRIV and its canary     as the setup made them
#   BROKER_BIN    the installed broker (the config's brokerHelper; the Mac's
#                 KoalaBroker.app)
#   STATE_ROOT    the manager's state root ($RUN/roots/state)
#   the hostile TLS upstream (b01a1_upstream.py), PIN and ORIGIN
#   the policy in <stateRoot>/broker/policies, then the manager restarted
#                 (on the Mac it was written before the manager started)
#   cleanup       the setup's, without its macOS steps: it removes the
#                 credential, keeps the broker's logs, stops the system,
#                 and records whether the credential remains
TAG="${TOKEN:0:8}"; SERVICE=dev.koala.broker-credential.v1; ACCOUNT="b01a2b-$TAG"
PRIV="$(mktemp -d /tmp/koala-b01a2b-priv.XXXXXX)"; chmod 700 "$PRIV"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker"
UPSTREAM_PID=""; CANARY_MADE=""
BROKER_BIN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["brokerHelper"])' "$RUN/manager.json")"
STATE_ROOT="$RUN/roots/state"
cleanup() {
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    "$KOALA" --socket "$SOCK" credential rm "$ACCOUNT" >"$EVIDENCE/credential-rm.txt" 2>&1 || true
  fi
  cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
  [[ -n "$UPSTREAM_PID" ]] && kill "$UPSTREAM_PID" >/dev/null 2>&1 || true
  if [[ -n "$CANARY_MADE" ]]; then
    security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    echo "present" >"$EVIDENCE/keychain-after.txt"; echo "B01A2b: CREDENTIAL REMAINS ($ACCOUNT)" >&2
  else
    echo "absent" >"$EVIDENCE/keychain-after.txt"
  fi
}
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/b01a1_upstream.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" >"$EVIDENCE/broker/upstream.log" 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("b2" + secrets.token_hex(20))' "$PRIV/canary"
chmod 600 "$PRIV/canary"
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
mkdir -p -m 700 "$STATE_ROOT/broker/policies"
python3 - "$STATE_ROOT/broker/policies/b01a2b-test.json" "$ORIGIN" "$PIN" "$ACCOUNT" <<'PYC'
import json, os, sys
path, origin, pin, account = sys.argv[1:5]
policy = {"version": 1, "name": "b01a2b-test", "upstream": {"origin": origin, "tlsPinSHA256": pin},
  "auth": {"scheme": "bearer", "credential": account},
  "rules": [{"method": "POST", "path": "/v1/chat/completions"}, {"method": "GET", "path": "/v1/models"}],
  "requestHeaders": ["content-type", "accept"], "responseHeaders": ["content-type", "x-request-id"],
  "body": {"maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": {"model": ["model-a"]}},
  "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 4, "timeoutSeconds": 30, "idleSeconds": 10},
  "guestEnvironment": {"OPENAI_BASE_URL": "http://{grant}.broker.koala.internal/v1", "OPENAI_API_KEY": "koala-brokered"}}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(policy, indent=1).encode()); os.close(fd)
PYC
cp "$STATE_ROOT/broker/policies/b01a2b-test.json" "$EVIDENCE/broker/policy.json"
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
