# L08D1: B01B2's setup on Linux, before its body (l08_run_suite.sh).
#   TAG, SERVICE, KEYS, account(), PRIV/keys (the five canary keys)   as the setup made them
#   IMAGE         Docker Hub's python:3.12-alpine (the registry pin removed, as the setup did)
#   WHEELS, SHARE the pinned wheels and guest.py, shared read-only; the wheels
#                 for this host's guests (musllinux_1_2_x86_64; the Mac's were aarch64)
#   the chat stand-in (b01b2_chat.py), PIN and ORIGIN
#   BROKER_BIN, STATE_ROOT, and the setup's cleanup without its macOS steps
IMAGE="${KOALA_B01B2_IMAGE:-docker.io/library/python:3.12-alpine}"
WHEELS=(python-telegram-bot==22.8 slack_sdk==3.45.0)
TAG="${TOKEN:0:8}"; SERVICE=dev.koala.broker-credential.v1
KEYS=(telegram telegram-odd slack-bot slack-app discord)
account() { echo "b01b2-$TAG-$1"; }
PRIV="$(mktemp -d /tmp/koala-b01b2-priv.XXXXXX)"; chmod 700 "$PRIV"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN/share/wheels" "$PRIV/keys"
CHAT_PID=""; CANARY_MADE=""
BROKER_BIN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["brokerHelper"])' "$RUN/manager.json")"
STATE_ROOT="$RUN/roots/state"
cleanup() {
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    for key in "${KEYS[@]}"; do
      "$KOALA" --socket "$SOCK" credential rm "$(account "$key")" >>"$EVIDENCE/credential-rm-trap.txt" 2>&1 || true
    done
  fi
  cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
  [[ -n "$CHAT_PID" ]] && kill "$CHAT_PID" >/dev/null 2>&1 || true
  : >"$EVIDENCE/keychain-after.txt"
  for key in "${KEYS[@]}"; do
    [[ -n "$CANARY_MADE" ]] && security delete-generic-password -s "$SERVICE" -a "$(account "$key")" \
      >>"$EVIDENCE/keychain-delete.txt" 2>&1 || true
    if security find-generic-password -s "$SERVICE" -a "$(account "$key")" >/dev/null 2>&1; then
      echo "$key present" >>"$EVIDENCE/keychain-after.txt"; echo "B01B2: CREDENTIAL REMAINS ($(account "$key"))" >&2
    else
      echo "$key absent" >>"$EVIDENCE/keychain-after.txt"
    fi
  done
}
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$IMAGE" >"$EVIDENCE/image-reference.txt"
echo "$TAG" >"$EVIDENCE/tag.txt"
python3 -m pip download --quiet --disable-pip-version-check --only-binary=:all: --python-version 3.12 --implementation cp \
  --platform musllinux_1_2_x86_64 --platform any -d "$RUN/share/wheels" "${WHEELS[@]}" >"$EVIDENCE/wheels-download.txt" 2>&1
(cd "$RUN/share/wheels" && shasum -a 256 ./*) >"$EVIDENCE/wheels.sha256"
cp "$SCRIPT_DIR/b01b2_guest.py" "$RUN/share/guest.py"
chmod -R go+rX "$RUN/share"
SHARE="$(cd "$RUN/share" && pwd -P)"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 - "$PRIV/keys" <<'PYC'
import os, secrets, string, sys
d = sys.argv[1]
alphabet = string.ascii_letters + string.digits + "_-"
keys = {"telegram": f"{secrets.randbelow(9 * 10**9) + 10**9}:AA" + "".join(secrets.choice(alphabet) for _ in range(33)),
        "telegram-odd": "o6/" + secrets.token_hex(10) + "+=?#%&!$*" + secrets.token_hex(4),
        "slack-bot": "xoxb-" + secrets.token_hex(20), "slack-app": "xapp-" + secrets.token_hex(20),
        "discord": secrets.token_urlsafe(30).replace("-", "x").replace("_", "y") + ".b01b2"}
for name, value in keys.items():
    fd = os.open(os.path.join(d, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, value.encode()); os.close(fd)
PYC
python3 "$SCRIPT_DIR/b01b2_chat.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" "$PRIV/keys" "$TAG" >"$EVIDENCE/broker/upstream.log" 2>&1 &
CHAT_PID=$!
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
