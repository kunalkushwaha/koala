#!/bin/bash
# R02M: the credential broker from an installed release archive. The archive
# is installed into a test root (`system install --root`), the way a user
# installs it, so the packaged KoalaBroker.app, re-signed by the installer,
# runs with the installed manager and koala-net. Then: a template-made policy
# whose key is a random canary in the user's LOGIN keychain (approved for the
# agent track: unique, deleted in a cleanup trap and checked), a stand-in TLS
# model (b01a3_model.py), a lean Alpine VM with no internet and one broker
# grant, a request from the guest, a refused model, and a canary scan.
#
#   test-r02m.sh ARCHIVE
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARCHIVE="$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VM's network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"; TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02m/evidence/$STAMP"
RUN="/tmp/koala-r02m-$TAG"           # short: worker socket paths live under the root
PRIV="$(mktemp -d /tmp/koala-r02m-priv.XXXXXX)"
INSTALL="$RUN/root"
SERVICE=dev.koala.broker-credential.v1
ACCOUNT="r02m-$TAG"; POLICY="r02m-ai"; MODEL="m-r02m"; MARK="m-r02m-$TAG"
mkdir -p "$EVIDENCE/cases" "$RUN/pkg"; chmod 700 "$EVIDENCE" "$RUN" "$PRIV"
echo "evidence: $EVIDENCE"
INSTALLED=""; MODEL_PID=""; CANARY_MADE=""
K() { "$KOALA" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    [[ -n "$CANARY_MADE" ]] && K credential rm "$ACCOUNT" >"$EVIDENCE/credential-rm-trap.txt" 2>&1 || true
    K system uninstall --root "$INSTALL" --purge --yes --stop-vms >"$EVIDENCE/purge-trap.txt" 2>&1 || true
  fi
  [[ -n "$MODEL_PID" ]] && kill "$MODEL_PID" >/dev/null 2>&1 || true
  if [[ -n "$CANARY_MADE" ]]; then
    security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    echo present >"$EVIDENCE/keychain-after.txt"; echo "R02M: LOGIN KEYCHAIN CANARY REMAINS ($ACCOUNT)" >&2
  else
    echo absent >"$EVIDENCE/keychain-after.txt"
  fi
  launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  pkill -f -- "$INSTALL/" >/dev/null 2>&1 || true
  rm -rf "$RUN" "$PRIV"
  # A --root purge also removes the user's shared ~/.koala/run (R02L): put it back.
  mkdir -p "$HOME/.koala/run"; chmod 700 "$HOME/.koala" "$HOME/.koala/run"
}
trap cleanup EXIT INT TERM
{ sw_vers; git -C "$ROOT" rev-parse HEAD; shasum -a 256 "$ARCHIVE"; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

tar -xzf "$ARCHIVE" -C "$RUN/pkg"
KOALA="$(ls -d "$RUN"/pkg/koala-*)/bin/koala"
kcase version -- --version
kcase install -- system install --root "$INSTALL" --json
INSTALLED=1
kcase system-info -- system info
kcase policy-templates -- policy templates --json

# The stand-in model on TLS, pinned by its own leaf.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/b01a3_model.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/upstream-capture.jsonl" "$MODEL" >"$EVIDENCE/upstream.log" 2>&1 &
MODEL_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"

# The canary: random, in a private file, given on stdin.
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("r6" + secrets.token_hex(20))' "$PRIV/canary"
CANARY_MADE=1
set +e; K policy create "$POLICY" --template openai --model "$MODEL" --credential "$ACCOUNT" --origin "$ORIGIN" \
  --tls-pin "$PIN" --value-stdin --json <"$PRIV/canary" >"$EVIDENCE/cases/policy-create.out" 2>"$EVIDENCE/cases/policy-create.err"
echo $? >"$EVIDENCE/cases/policy-create.exit"; set -e
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-during.txt"
kcase policy-inspect -- policy inspect "$POLICY"

kcase create -- create bt --image docker.io/library/alpine:3 --mode service --no-internet --broker "ai=$POLICY" \
  --wait --timeout 600 -- sleep 3600
kcase start -- start bt --wait --timeout 600
kcase inspect -- inspect bt
body() { printf '{"model": "%s", "messages": [{"role": "user", "content": "%s"}]}' "$1" "$2"; }
kcase guest-env -- exec bt -- /bin/sh -c 'echo "OPENAI_API_KEY=$OPENAI_API_KEY"; echo "OPENAI_BASE_URL=$OPENAI_BASE_URL"'
kcase guest-call -- exec bt -- wget -q -T 30 -O - --header "Content-Type: application/json" \
  --post-data "$(body "$MODEL" "hello $MARK")" http://ai.broker.koala.internal/v1/chat/completions
kcase guest-refused -- exec bt -- /bin/sh -c "wget -q -T 30 -O - --header 'Content-Type: application/json' \
  --post-data '$(body other-model refused)' http://ai.broker.koala.internal/v1/chat/completions 2>&1; echo \" exit=\$?\""
kcase guest-internet -- exec bt -- /bin/sh -c 'wget -q -T 8 -O /dev/null https://example.com 2>&1; echo " exit=$?"'
kcase policy-status -- policy status --json
kcase stop -- stop bt --wait --timeout 300

# The canary scan runs while the canary exists: evidence, the installed root, host ps.
ps -axww -o args >"$RUN/ps.txt"
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" \( -name 'koala*' -o -name '*broker*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
CANARY_FILE="$PRIV/canary" python3 "$SCRIPT_DIR/validate_r02m.py" scan "$EVIDENCE" "$INSTALL" "$RUN/ps.txt" \
  >"$EVIDENCE/canary-scan.json"
kcase rm -- rm bt --wait --timeout 300
kcase policy-rm -- policy rm "$POLICY"
kcase credential-rm -- credential rm "$ACCOUNT"
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-after-rm.txt" \
  || echo absent >"$EVIDENCE/keychain-after-rm.txt"
kcase purge -- system uninstall --root "$INSTALL" --purge --yes --stop-vms --json
INSTALLED=""
pgrep -f -- "$INSTALL/" >"$EVIDENCE/processes-final.txt" || true
date +%s >"$EVIDENCE/ended-epoch.txt"
pmset -g log 2>/dev/null | grep -E '^[0-9-]+ [0-9:]+ [+-][0-9]{4} (Sleep|DarkWake|Wake) ' >"$EVIDENCE/pmset-sleep.txt" || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_r02m.py" check "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
