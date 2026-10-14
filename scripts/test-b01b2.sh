#!/bin/bash
# B01B2: chat-platform keys on the host, on the launchd production manager
# (B01A3's setup, with this checkout's build). Five policies are made with
# `koala policy create` from the built-in telegram, slack and discord
# templates, each with a random canary key in the user's LOGIN keychain
# (approved for the agent track: uniquely named, deleted in a cleanup trap and
# checked): a Telegram-format token, a token that needs percent-encoding in
# the path, a Slack bot token, a Slack app-level token and a Discord bot token.
# A stand-in for the three APIs (b01b2_chat.py, TLS, pinned) checks each key.
# A lean Python VM with internet off and five broker grants installs the
# pinned, unmodified python-telegram-bot and slack_sdk from wheels shared
# read-only, then runs b01b2_guest.py: the libraries' journeys, Discord REST,
# requests outside the policies, and responses that reflect the key. Then a
# canary scan of the evidence, VM state, process lists and crash reports.
#
#   test-b01b2.sh      KOALA_B01B2_IMAGE=REF overrides the Python image
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
IMAGE="${KOALA_B01B2_IMAGE:-docker.io/library/python:3.12-alpine}"
WHEELS=(python-telegram-bot==22.8 slack_sdk==3.45.0)
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/b01b2/evidence/$STAMP"
BUILD="${KOALA_B01B2_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-b01b2-$TAG"
PRIV="$(mktemp -d /tmp/koala-b01b2-priv.XXXXXX)"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN/share/wheels" "$PRIV/keys"
chmod 700 "$EVIDENCE" "$RUN" "$PRIV"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/b01b2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/b01b2/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VM's network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
SERVICE=dev.koala.broker-credential.v1
KEYS=(telegram telegram-odd slack-bot slack-app discord)
account() { echo "b01b2-$TAG-$1"; }
echo "evidence: $EVIDENCE"
INSTALLED=""; CHAT_PID=""; CANARY_MADE=""
cleanup() {
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    for key in "${KEYS[@]}"; do
      "$KOALA" --socket "$SOCK" credential rm "$(account "$key")" >>"$EVIDENCE/credential-rm-trap.txt" 2>&1 || true
    done
  fi
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  [[ -n "$CHAT_PID" ]] && kill "$CHAT_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  : >"$EVIDENCE/keychain-after.txt"
  for key in "${KEYS[@]}"; do
    # Each item trusts only the broker; Apple's `security` tool can delete it.
    [[ -n "$CANARY_MADE" ]] && security delete-generic-password -s "$SERVICE" -a "$(account "$key")" \
      >>"$EVIDENCE/keychain-delete.txt" 2>&1 || true
    if security find-generic-password -s "$SERVICE" -a "$(account "$key")" >/dev/null 2>&1; then
      echo "$key present" >>"$EVIDENCE/keychain-after.txt"; echo "B01B2: LOGIN KEYCHAIN CANARY REMAINS ($(account "$key"))" >&2
    else
      echo "$key absent" >>"$EVIDENCE/keychain-after.txt"
    fi
  done
  rm -rf "$RUN" "$PRIV"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; python3 --version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$IMAGE" >"$EVIDENCE/image-reference.txt"
echo "$TAG" >"$EVIDENCE/tag.txt"

# --- Build: production binaries, the broker bundle and the guest tools (as B01A3).
for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor koala-broker; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tail -1 >>"$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"
cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
cp "$REL/koala-broker" "$RUN/koala-broker"
bash "$ROOT/scripts/koala-broker-app.sh" "$RUN/koala-broker" "$RUN/KoalaBroker.app"
BROKER_BIN="$RUN/KoalaBroker.app/Contents/MacOS/koala-broker"
codesign -d --entitlements :- "$RUN/KoalaBroker.app" >"$EVIDENCE/broker/entitlements.plist" 2>/dev/null
APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"
cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor \
  --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-b01b2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-b01b2-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-b01b2-$TAG" koala-b01b2-guest-builder >/dev/null
docker cp "koala-b01b2-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-b01b2-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-b01b2-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

# --- The guest's libraries: pinned wheels from PyPI, recorded, shared read-only.
python3 -m pip download --quiet --disable-pip-version-check --only-binary=:all: --python-version 3.12 --implementation cp \
  --platform musllinux_1_2_aarch64 --platform any -d "$RUN/share/wheels" "${WHEELS[@]}" >"$EVIDENCE/wheels-download.txt" 2>&1
(cd "$RUN/share/wheels" && shasum -a 256 ./*) >"$EVIDENCE/wheels.sha256"
cp "$SCRIPT_DIR/b01b2_guest.py" "$RUN/share/guest.py"
chmod -R go+rX "$RUN/share"
SHARE="$(cd "$RUN/share" && pwd -P)"

# --- The stand-in, on TLS, pinned by its own leaf; the canaries in private files.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 - "$PRIV/keys" <<'PY'
import os, secrets, string, sys
d = sys.argv[1]
alphabet = string.ascii_letters + string.digits + "_-"
keys = {"telegram": f"{secrets.randbelow(9 * 10**9) + 10**9}:AA" + "".join(secrets.choice(alphabet) for _ in range(33)),
        # Bytes the path must encode: / + = ? # % & ! $ * (never " or \, which JSON escapes).
        "telegram-odd": "o6/" + secrets.token_hex(10) + "+=?#%&!$*" + secrets.token_hex(4),
        "slack-bot": "xoxb-" + secrets.token_hex(20), "slack-app": "xapp-" + secrets.token_hex(20),
        "discord": secrets.token_urlsafe(30).replace("-", "x").replace("_", "y") + ".b01b2"}
for name, value in keys.items():
    fd = os.open(os.path.join(d, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, value.encode()); os.close(fd)
PY
python3 "$SCRIPT_DIR/b01b2_chat.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" "$PRIV/keys" "$TAG" >"$EVIDENCE/broker/upstream.log" 2>&1 &
CHAT_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"

python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$BROKER_BIN" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
c["networkHelper"] = sys.argv[2]; c["brokerHelper"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
STATE_ROOT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["stateRoot"])' "$RUN/manager.json")"
python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" <<'PY'
import plistlib, sys
plist, manager, config, log = sys.argv[1:5]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log}, handle)
PY
chmod 644 "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
INSTALLED=1

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
gx() {  # NAME SCRIPT: a shell command in the VM
  set +e; K exec chat -- /bin/sh -c "$2" </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
  echo $? >"$EVIDENCE/guest/$1.exit"; set -e
}
create() {  # CASE POLICY KEY ARGS...: `koala policy create`, the key from its private file on stdin
  local name="$1" policy="$2" key="$3"; shift 3
  set +e; K policy create "$policy" "$@" --credential "$(account "$key")" --origin "$ORIGIN" --tls-pin "$PIN" \
    --value-stdin --json <"$PRIV/keys/$key" >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
kcase policy-templates -- policy templates
kcase policy-templates-json -- policy templates --json
kcase policy-print-tg -- policy create b01b2-tg --template telegram --allow updates,messages,files \
  --credential "$(account telegram)" --origin "$ORIGIN" --tls-pin "$PIN" --print
CANARY_MADE=1
create policy-create-tg b01b2-tg telegram --template telegram --allow updates,messages,files
create policy-create-tgodd b01b2-tgodd telegram-odd --template telegram
create policy-create-slack b01b2-slack slack-bot --template slack
create policy-create-slackapp b01b2-slackapp slack-app --template slack --allow socket-mode
create policy-create-discord b01b2-discord discord --template discord
: >"$EVIDENCE/keychain-during.txt"
for key in "${KEYS[@]}"; do
  security find-generic-password -s "$SERVICE" -a "$(account "$key")" >/dev/null 2>&1 \
    && echo "$key present" >>"$EVIDENCE/keychain-during.txt" || echo "$key absent" >>"$EVIDENCE/keychain-during.txt"
done
kcase policy-inspect-tg -- policy inspect b01b2-tg
kcase policy-inspect-tg-json -- policy inspect b01b2-tg --json
kcase policy-inspect-discord -- policy inspect b01b2-discord
kcase policy-list -- policy list

# The main grants come last: two grants from one template set the same
# variables, and the later grant's values win.
kcase create -- create chat --image "$IMAGE" --mode service --no-internet --mount "$SHARE:/b01b2:ro" \
  --broker tgodd=b01b2-tgodd --broker tg=b01b2-tg --broker slackapp=b01b2-slackapp --broker slack=b01b2-slack \
  --broker discord=b01b2-discord --wait --timeout 900 -- sleep 7200
kcase inspect-created -- inspect chat --json
kcase start -- start chat --wait --timeout 900
kcase inspect -- inspect chat
kcase image-list -- image list --json
gx internet-off 'wget -q -T 8 -O /dev/null https://example.com 2>&1; echo "exit=$?"'
gx pip-install "pip install --disable-pip-version-check --root-user-action=ignore --no-index --find-links /b01b2/wheels \
  ${WHEELS[*]} 2>&1"
gx env 'env | grep -E "^(TELEGRAM|SLACK|DISCORD)_" | sort'
date +%s >"$EVIDENCE/guest/journeys.began"
gx journeys "timeout 300 python3 /b01b2/guest.py $TAG"
date +%s >"$EVIDENCE/guest/journeys.ended"
kcase policy-status -- policy status --json
kcase stop -- stop chat --wait --timeout 300

# --- The canary scan, while the canaries exist; then teardown.
ps -axww -o args >"$RUN/ps.txt"
cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" \( -name 'koala*' -o -name '*broker*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
python3 "$SCRIPT_DIR/validate_b01b2.py" scan "$EVIDENCE" "$PRIV/keys" "$RUN/roots" "$RUN/rt" "$RUN/ps.txt" \
  "$EVIDENCE/crash-reports.txt" >"$EVIDENCE/canary-scan.json"
kcase rm -- rm chat --wait --timeout 300
for policy in b01b2-tg b01b2-tgodd b01b2-slack b01b2-slackapp b01b2-discord; do kcase "policy-rm-$policy" -- policy rm "$policy"; done
for key in "${KEYS[@]}"; do kcase "credential-rm-$key" -- credential rm "$(account "$key")"; done
: >"$EVIDENCE/keychain-after-rm.txt"
for key in "${KEYS[@]}"; do
  security find-generic-password -s "$SERVICE" -a "$(account "$key")" >/dev/null 2>&1 \
    && echo "$key present" >>"$EVIDENCE/keychain-after-rm.txt" || echo "$key absent" >>"$EVIDENCE/keychain-after-rm.txt"
done
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
# The broker exits when the manager's control socket closes; allow 10 s.
for WAITED in $(seq 0 20); do
  pgrep -f -- "--run-dir $RUN/rt/" >/dev/null || pgrep -f -- "$BROKER_BIN" >/dev/null || break
  sleep 0.5
done
echo "$WAITED" >"$EVIDENCE/exit-wait-halfseconds.txt"
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
pgrep -f -- "$BROKER_BIN" >"$EVIDENCE/broker/pids-final.txt" || true
date +%s >"$EVIDENCE/ended-epoch.txt"
pmset -g log 2>/dev/null | grep -E '^[0-9-]+ [0-9:]+ [+-][0-9]{4} (Sleep|DarkWake|Wake) ' >"$EVIDENCE/pmset-sleep.txt" || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_b01b2.py" check "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
