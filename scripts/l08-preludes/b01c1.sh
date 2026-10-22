# L08D1: B01C1's setup on Linux, before its body (l08_run_suite.sh).
#   TAG, SERVICE, ACCOUNTS, APP_ID, INSTALLATION, PRIV (the App's keys: PKCS#1,
#                 PKCS#8, a garbage one)          as the setup made them
#   IMAGE         the setup's image (Docker Hub; the registry pin removed, as the setup did)
#   SHARE         guest.py, shared read-only
#   the GitHub stand-in (b01c1_github.py), PIN and ORIGIN
#   BROKER_BIN, STATE_ROOT, and the setup's cleanup without its macOS steps
IMAGE="${KOALA_B01C1_IMAGE:-docker.io/library/python:3.12-alpine}"
TAG="${TOKEN:0:8}"; SERVICE=dev.koala.broker-credential.v1
ACCOUNTS=("b01c1-$TAG" "b01c1-$TAG-pkcs8" "b01c1-$TAG-garbage")
APP_ID="$(( (RANDOM << 8 | RANDOM) % 900000 + 100000 ))"; INSTALLATION=4242
PRIV="$(mktemp -d /tmp/koala-b01c1-priv.XXXXXX)"; chmod 700 "$PRIV"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN/share"
GITHUB_PID=""; CANARY_MADE=""
BROKER_BIN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["brokerHelper"])' "$RUN/manager.json")"
STATE_ROOT="$RUN/roots/state"
cleanup() {
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    for account in "${ACCOUNTS[@]}"; do
      "$KOALA" --socket "$SOCK" credential rm "$account" >>"$EVIDENCE/credential-rm-trap.txt" 2>&1 || true
    done
  fi
  cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
  [[ -n "$GITHUB_PID" ]] && kill "$GITHUB_PID" >/dev/null 2>&1 || true
  : >"$EVIDENCE/keychain-after.txt"
  for account in "${ACCOUNTS[@]}"; do
    [[ -n "$CANARY_MADE" ]] && security delete-generic-password -s "$SERVICE" -a "$account" \
      >>"$EVIDENCE/keychain-delete.txt" 2>&1 || true
    if security find-generic-password -s "$SERVICE" -a "$account" >/dev/null 2>&1; then
      echo "${account#b01c1-$TAG} present" >>"$EVIDENCE/keychain-after.txt"; echo "B01C1: CREDENTIAL REMAINS ($account)" >&2
    else
      echo "${account#b01c1-$TAG} absent" >>"$EVIDENCE/keychain-after.txt"
    fi
  done
}
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$IMAGE" >"$EVIDENCE/image-reference.txt"
echo "$TAG" >"$EVIDENCE/tag.txt"; echo "$APP_ID" >"$EVIDENCE/app-id.txt"
# PKCS#1 as the setup meant: OpenSSL 3's genrsa writes PKCS#8 by default
# (LibreSSL, the Mac's, writes PKCS#1), so -traditional asks for it.
openssl genrsa -traditional -out "$PRIV/app.pem" 2048 2>/dev/null
openssl pkcs8 -topk8 -nocrypt -in "$PRIV/app.pem" -out "$PRIV/app8.pem"
openssl rsa -in "$PRIV/app.pem" -pubout -out "$PRIV/app-public.pem" 2>/dev/null
printf -- '-----BEGIN RSA PRIVATE KEY-----\nbm90IGEga2V5\n-----END RSA PRIVATE KEY-----\n' >"$PRIV/garbage.pem"
head -1 "$PRIV/app.pem" >"$EVIDENCE/key-pkcs1-header.txt"; head -1 "$PRIV/app8.pem" >"$EVIDENCE/key-pkcs8-header.txt"
cp "$SCRIPT_DIR/b01c1_guest.py" "$RUN/share/guest.py"
chmod -R go+rX "$RUN/share"
SHARE="$(cd "$RUN/share" && pwd -P)"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/b01c1_github.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" "$PRIV/app-public.pem" "$APP_ID" "$INSTALLATION" "$PRIV" "$TAG" \
  >"$EVIDENCE/broker/upstream.log" 2>&1 &
GITHUB_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"
python3 - "$RUN/manager.json" <<'PYC'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYC
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
