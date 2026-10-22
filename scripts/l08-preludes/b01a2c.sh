# L08D1: B01A2C's setup on Linux, before its body (l08_run_suite.sh).
#   TAG, SERVICE, ACCOUNT, PRIV and its canary     as the setup made them
#   BROKER_BIN    the installed broker (the config's brokerHelper; the Mac's
#                 KoalaBroker.app)
#   STATE_ROOT    the manager's state root ($RUN/roots/state)
#   the hostile TLS upstream (b01a1_upstream.py), PIN and ORIGIN
#   the policy files the body adds with `koala policy add` ($RUN/policy.json,
#                 policy-model-b.json, bad-policy.json), as the setup wrote them
#   cleanup       the setup's, without its macOS steps: it removes the
#                 credential, keeps the broker's logs, stops the system,
#                 and records whether the credential remains
TAG="${TOKEN:0:8}"; SERVICE=dev.koala.broker-credential.v1; ACCOUNT="b01a2c-$TAG"
PRIV="$(mktemp -d /tmp/koala-b01a2c-priv.XXXXXX)"; chmod 700 "$PRIV"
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
    echo "present" >"$EVIDENCE/keychain-after.txt"; echo "B01A2c: CREDENTIAL REMAINS ($ACCOUNT)" >&2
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
# The policy file, added later with `koala policy add` (the manager stores it).
python3 - "$RUN/policy.json" "$ORIGIN" "$PIN" "$ACCOUNT" "model-a" <<'PYC'
import json, os, sys
path, origin, pin, account, model = sys.argv[1:6]
policy = {"version": 1, "name": "b01a2c-test", "upstream": {"origin": origin, "tlsPinSHA256": pin},
  "auth": {"scheme": "bearer", "credential": account},
  "rules": [{"method": "POST", "path": "/v1/chat/completions"}, {"method": "GET", "path": "/v1/models"}],
  "requestHeaders": ["content-type", "accept"], "responseHeaders": ["content-type", "x-request-id"],
  "body": {"maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": {"model": [model]}},
  "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 4, "timeoutSeconds": 30, "idleSeconds": 10},
  "guestEnvironment": {"OPENAI_BASE_URL": "http://{grant}.broker.koala.internal/v1", "OPENAI_API_KEY": "koala-brokered"}}
open(path, "w").write(json.dumps(policy, indent=1))
PYC
sed 's/"model-a"/"model-b"/' "$RUN/policy.json" >"$RUN/policy-model-b.json"
printf '{"version": 1, "name": "bad", "upstream": {"origin": "http://evil.example"}}' >"$RUN/bad-policy.json"
cp "$RUN/policy.json" "$EVIDENCE/broker/policy.json"
