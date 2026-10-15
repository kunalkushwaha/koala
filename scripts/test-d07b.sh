#!/bin/bash
# D07b/D07e: the X agent example (examples/x-agent), driven through its own
# x-agent.sh, on the launchd production manager (B01A3's setup, with this
# checkout's build).
# The model is a stand-in (d07b_model.py, TLS, pinned) reached through the
# broker: a policy from the openai template whose key is a random canary in
# the user's LOGIN keychain (agent track: unique, deleted in a cleanup trap
# and checked). The site is mini-X (d07b_minix.py), with X's page structure,
# on the Mac through a host-service grant. Phases:
#   1 signed out    the agent waits; its guardrails, case by case (guard_test.py)
#   2 signed in     (as you would in the live view) it reads and replies within
#                   the guardrails: perDay 3, minGapSeconds 5, per author 1; and
#                   posts the approved text once (compose, D07c)
#   3 stop, start   it resumes, keeps the day's limit, the session holds
#   4 dry run       drafts, nothing posted
#   5 approve       x-agent.sh drafts, then approve: only those, as they are,
#                   within the guard; the model isn't asked (D07c, D07e)
#   6 stop file     it stops
#
#   test-d07b.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
REPOSITORY=docker.io/library/debian; TAG_NAME=trixie-slim
ME=koala_agent; MODEL=gpt-4.1-mini
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/d07b/evidence/$STAMP"
BUILD="${KOALA_D07B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-d07b-$TAG"
PRIV="$(mktemp -d /tmp/koala-d07b-priv.XXXXXX)"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/agent" "$EVIDENCE/broker" "$RUN/share"
chmod 700 "$EVIDENCE" "$RUN" "$PRIV"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/d07b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/d07b/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
SERVICE=dev.koala.broker-credential.v1; ACCOUNT="d07b-$TAG"; POLICY="d07b-ai"
echo "evidence: $EVIDENCE"
INSTALLED=""; MINIX_PID=""; MODEL_PID=""; CANARY_MADE=""
cleanup() {
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    "$KOALA" --socket "$SOCK" credential rm "$ACCOUNT" >>"$EVIDENCE/credential-rm-trap.txt" 2>&1 || true
  fi
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  [[ -n "$MINIX_PID" ]] && kill "$MINIX_PID" >/dev/null 2>&1 || true
  [[ -n "$MODEL_PID" ]] && kill "$MODEL_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  [[ -n "$CANARY_MADE" ]] && security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" >>"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    echo present >"$EVIDENCE/keychain-after.txt"; echo "D07B: LOGIN KEYCHAIN CANARY REMAINS ($ACCOUNT)" >&2
  else
    echo absent >"$EVIDENCE/keychain-after.txt"
  fi
  rm -rf "$RUN" "$PRIV"
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; python3 --version; git -C "$ROOT" rev-parse HEAD
  echo "status:"; git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$TAG" >"$EVIDENCE/tag.txt"
# The tag's digest, from Docker Hub (an anonymous pull token; never printed).
HUB_TOKEN="$(curl -s -m 30 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull' \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
DIGEST="$(curl -sI -m 30 -H "Authorization: Bearer $HUB_TOKEN" -H 'Accept: application/vnd.oci.image.index.v1+json' \
  -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/library/debian/manifests/$TAG_NAME" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
unset HUB_TOKEN
IMAGE="$REPOSITORY@$DIGEST"
echo "$REPOSITORY:$TAG_NAME -> $IMAGE" >"$EVIDENCE/image-reference.txt"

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
  --tag koala-d07b-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-d07b-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-d07b-$TAG" koala-d07b-guest-builder >/dev/null
docker cp "koala-d07b-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-d07b-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-d07b-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

# --- The guest's files, the stand-ins, the canary.
EXAMPLE="$ROOT/examples/x-agent"
cp "$SCRIPT_DIR/d07b/login.py" "$SCRIPT_DIR/d07b/guard_test.py" "$RUN/share/"
python3 "$SCRIPT_DIR/d07b_minix.py" "$RUN/minix.port" "$EVIDENCE/minix-capture.jsonl" "$ME" >"$EVIDENCE/minix.log" 2>&1 &
MINIX_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/minix.port" ]] && break; sleep 0.1; done
MINIX_PORT="$(cat "$RUN/minix.port")"; SITE="http://host-1.koala.internal:$MINIX_PORT"
python3 - "$RUN/share" "$SITE" "$ME" "$MODEL" <<'PY'
import json, sys
share, site, me, model = sys.argv[1:5]
base = {"baseUrl": site, "me": me, "model": model, "sources": [{"kind": "home"}, {"kind": "search", "query": "koala"}],
        "replies": {"enabled": True, "dryRun": False, "perDay": 3, "minGapSeconds": 5, "jitterSeconds": 2,
                    "maxLength": 240, "perAuthorPerDay": 1},
        "compose": {"enabled": True, "topic": "koala", "dryRun": False, "perDay": 1, "minGapSeconds": 5,
                    "approvedText": "Approved: koala microVMs make browser agents easier to sandbox #koala"},
        "readEverySeconds": 8, "scrolls": 2, "typingDelayMs": [30, 90]}
json.dump(base, open(f"{share}/config-live.json", "w"), indent=1)
base["replies"].update(dryRun=True, perDay=5)  # approve (phase 5) keeps these settings, live
base["compose"].update(dryRun=True, approvedText="")
json.dump(base, open(f"{share}/config-dry.json", "w"), indent=1)
PY
chmod -R go+rX "$RUN/share"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 -c 'import secrets, sys; open(sys.argv[1], "w").write("d7" + secrets.token_hex(20))' "$PRIV/canary"
python3 "$SCRIPT_DIR/d07b_model.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/model.port" \
  "$EVIDENCE/broker/model-capture.jsonl" "$PRIV/canary" >"$EVIDENCE/broker/model.log" 2>&1 &
MODEL_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/model.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/model.port")"
VIEW_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"

python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$BROKER_BIN" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
c["networkHelper"] = sys.argv[2]; c["brokerHelper"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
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
gx() {  # NAME SCRIPT: a shell command in the VM, as root
  set +e; K exec browser -- /bin/bash -c "$2" </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
  echo $? >"$EVIDENCE/guest/$1.exit"; set -e
}
q() { K exec browser -- /bin/bash -c "$1" </dev/null 2>/dev/null || true; }  # a quiet query
XA() { KOALA="$KOALA" KOALA_SOCKET="$SOCK" X_AGENT_VM=browser X_AGENT_VOLUME=d07-profile X_AGENT_IMAGE="$IMAGE" \
  "$EXAMPLE/x-agent.sh" "$@"; }
xcase() {  # NAME ARGS...: x-agent.sh, as a user runs it
  local name="$1"; shift
  set +e; XA "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
ready() {  # NAME N: the Nth "ready" in the start log (up to 20 min), or the VM stopped
  local t0; t0="$(date +%s)"
  for _ in $(seq 240); do
    [[ "$(q 'grep -c ", ready$" /profile/start.log')" -ge "$2" ]] && break
    K inspect browser --json </dev/null 2>/dev/null | grep -q '"observedState" *: *"\(Stopped\|Failed\)"' && break
    sleep 5
  done
  echo $(( $(date +%s) - t0 )) >"$EVIDENCE/guest/$1.seconds"
}
until_true() {  # NAME SECONDS CONDITION: poll the VM until CONDITION (a shell test inside it) holds
  local t0; t0="$(date +%s)"
  while (( $(date +%s) - t0 < $2 )); do
    [[ "$(q "if $3; then echo yes; fi")" == "yes" ]] && break
    sleep 4
  done
  echo $(( $(date +%s) - t0 )) >"$EVIDENCE/guest/$1.seconds"
}
mark() { date +%s >"$EVIDENCE/phase-$1.epoch"; }
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
CANARY_MADE=1
set +e; K policy create "$POLICY" --template openai --model "$MODEL" --credential "$ACCOUNT" --origin "$ORIGIN" \
  --tls-pin "$PIN" --value-stdin --json <"$PRIV/canary" >"$EVIDENCE/cases/policy-create.out" 2>"$EVIDENCE/cases/policy-create.err"
echo $? >"$EVIDENCE/cases/policy-create.exit"; set -e
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-during.txt"
xcase up up --broker "$POLICY" --host-service "127.0.0.1:$MINIX_PORT" --port "$VIEW_PORT"
kcase inspect-created -- inspect browser --json
ready ready-1 1
gx env 'env | grep -E "^OPENAI_" | sort'
# The harness's own helpers (the example has none of its test files).
K exec browser -- mkdir -p /tmp/d07test </dev/null >/dev/null 2>&1
for f in login.py guard_test.py; do K cp "$RUN/share/$f" "browser:/tmp/d07test/$f" >/dev/null; done
gx test-files 'chmod 755 /tmp/d07test && chmod 644 /tmp/d07test/*.py && ls /tmp/d07test'

# --- Phase 1: the agent's settings, signed out.
mark 1
gx guard-test 'cd /tmp && runuser -u browser -- python3 -I /tmp/d07test/guard_test.py /x-agent/agent/xagent.py'
xcase config-live config "$RUN/share/config-live.json"
until_true signed-out 120 'grep -q "signed out: waiting" /profile/xagent/agent.log 2>/dev/null'

# --- Phase 2: signed in (as you would in the live view); reads and replies.
mark 2
gx login "python3 /tmp/d07test/login.py $SITE $ME"
until_true replies 420 '[ "$(wc -l </profile/xagent/posted.jsonl 2>/dev/null)" -ge 3 ] && grep -q "\"1008\"" /profile/xagent/tweets.jsonl 2>/dev/null'
sleep 40  # two more rounds: nothing more is posted
gx agent-log-2 'cat /profile/xagent/agent.log'

# --- Phase 3: stop and start; the agent resumes and keeps the day's limit.
mark 3
kcase stop-1 -- stop browser --wait --timeout 300
kcase start-2 -- start browser --wait --timeout 1800
ready ready-2 2
until_true resumed 120 'awk "/ start\$/ {n++} n >= 2 && /read [0-9]+ new posts/ {f = 1} END {exit !f}" /profile/xagent/agent.log'
sleep 30

# --- Phase 4: dry run.
mark 4
xcase config-dry config "$RUN/share/config-dry.json"
until_true drafts 180 '[ "$(wc -l </profile/xagent/drafts.jsonl 2>/dev/null)" -ge 3 ]'
sleep 20

# --- Phase 5: approve two drafts, as a user would: 1008's, and 1002's (alice,
# answered today: the guard must refuse it).
mark 5
xcase drafts drafts
number() { sed -n "s|^\[\([0-9]*\)\] @.*/status/$1\( .*\)\{0,1\}\$|\1|p" "$EVIDENCE/cases/drafts.out" | head -1; }
xcase approve approve "$(number 1008)" "$(number 1002)"
until_true approved 180 'grep -q "\"1008\"" /profile/xagent/posted.jsonl 2>/dev/null'
sleep 25  # another round: nothing more
xcase logs logs 50

# --- Phase 6: the stop file.
mark 6
xcase stop-agent stop-agent
until_true stopped 120 'grep -q "stop file" /profile/xagent/agent.log'
sleep 12
# "[x]agent.py": the pattern must not match this shell's own command line.
gx agent-running 'pgrep -f "python3 /x-agent/agent/[x]agent.py" >/dev/null && echo running || echo "not running"'
mark 7
for f in agent.log tweets.jsonl posted.jsonl drafts.jsonl decisions.jsonl unconfirmed.jsonl agent.stderr; do
  kcase "cp-$f" -- cp "browser:/profile/xagent/$f" "$EVIDENCE/agent/$f"
done
gx start-log 'cat /profile/start.log'
kcase policy-status -- policy status --json
kcase stop-2 -- stop browser --wait --timeout 300

# --- The canary scan, while the key exists; then teardown.
ps -axww -o args >"$RUN/ps.txt"
cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" \( -name 'koala*' -o -name '*broker*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
CANARY_FILE="$PRIV/canary" python3 "$SCRIPT_DIR/validate_d07b.py" scan "$EVIDENCE" "$RUN/roots" "$RUN/rt" "$RUN/ps.txt" \
  >"$EVIDENCE/canary-scan.json"
xcase down down --forget
kcase policy-rm -- policy rm "$POLICY"
kcase credential-rm -- credential rm "$ACCOUNT"
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-after-rm.txt" \
  || echo absent >"$EVIDENCE/keychain-after-rm.txt"
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
for _ in $(seq 0 20); do pgrep -f -- "--run-dir $RUN/rt/" >/dev/null || pgrep -f -- "$BROKER_BIN" >/dev/null || break; sleep 0.5; done
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
date +%s >"$EVIDENCE/ended-epoch.txt"
pmset -g log 2>/dev/null | grep -E '^[0-9-]+ [0-9:]+ [+-][0-9]{4} (Sleep|DarkWake|Wake) ' >"$EVIDENCE/pmset-sleep.txt" || true
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_d07b.py" check "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
