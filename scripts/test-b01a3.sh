#!/bin/bash
# B01A3: Hermes with its model key on the host, on the launchd production
# manager (the B01A2c setup). The VM spec, the broker policy and the `hermes
# config set` lines come from docs/user-guide/example-hermes.md, with only the
# substitutions recorded in guide-substitutions.json. The unmodified Hermes
# image (from docker.io, pinned by digest) runs in a lean service VM with
# internet off, no secrets and one broker grant; the App-Sandboxed koala-broker
# adds the key, a random canary in the user's LOGIN keychain (approved
# 2026-10-09: uniquely named, deleted in a cleanup trap and checked), on the
# TLS leg to a stand-in OpenAI-compatible model (b01a3_model.py). Hermes is
# used through `hermes chat -q`, its published gateway API and a tool call,
# while S03B's probe captures the guest NIC. Then the page's other paths
# (internet on, GRANT_REQUIRED) and a canary scan of evidence, VM state,
# process lists and crash reports.
#
# B01B1: the page's policy step is one `koala policy create` line, run with
# --credential (the run's canary item), --value-stdin, and --origin and
# --tls-pin for the stand-in, plus the template checks (--print equals the
# stored policy, list, upgrade, refusal to overwrite).
#
# W14: KOALA_B01A3_MODE=template runs the page's quick way instead, `koala
# create hermes --template hermes` (with the same test substitutions as
# --set values, --value-stdin and --yes), then the same journey and scan,
# plus the template's refusals, a failing setup, and a re-run that reuses
# the stored key, policy and volume.
#
#   test-b01a3.sh      KOALA_B01A3_IMAGE=REF overrides the pinned image
#                      KOALA_B01A3_MODE=guide (default) | template
set -euo pipefail
umask 077
unset VISUAL  # W11: `koala edit` prefers $VISUAL; the scripted $EDITOR must win
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
MODE="${KOALA_B01A3_MODE:-guide}"
[[ "$MODE" == guide || "$MODE" == template ]] || { echo "KOALA_B01A3_MODE is guide or template" >&2; exit 2; }
IMAGE="${KOALA_B01A3_IMAGE:-docker.io/nousresearch/hermes-agent@sha256:444b42594e7f467425872fc35e077a227d377f0fe0726bc818706d62175fad8b}"
GUIDE="$ROOT/docs/user-guide/example-hermes.md"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/b01a3/evidence/$STAMP"
BUILD="${KOALA_B01A3_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-b01a3-$TAG"
PRIV="$(mktemp -d /tmp/koala-b01a3-priv.XXXXXX)"
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN"
chmod 700 "$EVIDENCE" "$RUN" "$PRIV"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/b01a3/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/b01a3/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
# A closed lid sleeps the Mac (DarkWake) despite caffeinate, and the manager
# then suspends network sessions as designed: the run would prove nothing.
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VM's network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
SERVICE=dev.koala.broker-credential.v1
ACCOUNT="b01a3-$TAG"
echo "evidence: $EVIDENCE"
INSTALLED=""; MODEL_PID=""; CAPTURE_PID=""; CANARY_MADE=""
cleanup() {
  [[ -n "$CAPTURE_PID" ]] && kill "$CAPTURE_PID" >/dev/null 2>&1 || true
  if [[ -n "$INSTALLED" && -n "$CANARY_MADE" ]]; then
    "$KOALA" --socket "$SOCK" credential rm "$ACCOUNT" >"$EVIDENCE/credential-rm.txt" 2>&1 || true
  fi
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
  [[ -n "${STATE_ROOT:-}" ]] && cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  [[ -n "$MODEL_PID" ]] && kill "$MODEL_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  if [[ -n "$CANARY_MADE" ]]; then
    # The item trusts only the broker; Apple's `security` tool can delete it.
    security delete-generic-password -s "$SERVICE" -a "$ACCOUNT" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    echo "present" >"$EVIDENCE/keychain-after.txt"; echo "B01A3: LOGIN KEYCHAIN CANARY REMAINS ($ACCOUNT)" >&2
  else
    echo "absent" >"$EVIDENCE/keychain-after.txt"
  fi
  rm -rf "$RUN" "$PRIV"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"
echo "$IMAGE" >"$EVIDENCE/image-reference.txt"
echo "$MODE" >"$EVIDENCE/mode.txt"

# --- Build: production binaries, the broker bundle, guest tools and the probe.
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
  --tag koala-b01a3-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-b01a3-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-b01a3-$TAG" koala-b01a3-guest-builder >/dev/null
docker cp "koala-b01a3-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-b01a3-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-b01a3-$TAG" >/dev/null
docker run --rm --platform linux/arm64 -v "$SCRIPT_DIR/fixtures:/src:ro" -v "$RUN:/out" koala-b01a3-guest-builder \
  cc -static -O2 -Wall -Wextra -Werror -o /out/koala-s03b-probe /src/koala-s03b-probe.c >"$EVIDENCE/probe-build.txt" 2>&1
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

# --- The page's inputs, with the recorded test substitutions only.
cp "$GUIDE" "$EVIDENCE/example-hermes.md"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 - "$GUIDE" "$RUN" "$EVIDENCE" "$IMAGE" "$ACCOUNT" "$PIN" <<'PY'
import json, re, socket, sys
guide, run, evidence, image, account, pin = sys.argv[1:7]
text = open(guide).read()
# W11: the VM is one `koala create hermes ...` command, with line continuations.
vm_creates = [m.replace("\\\n", " ") for m in re.findall(r"^koala create hermes (?!--template)(?:.*\\\n)*.*$", text, re.M)]
# W14: the quick way, one line.
templates = re.findall(r"^koala create hermes --template hermes$", text, re.M)
assert len(templates) == 1, templates
assert len(vm_creates) == 1, vm_creates
vm_create = vm_creates[0].split()
assert not re.findall(r"```json", text), "the page has no JSON"
creates = [l.strip() for l in re.findall(r"^koala policy create .*$", text, re.M)]
assert len(creates) == 1, creates
create = creates[0].split()
policy_name, model = create[3], create[create.index("--model") + 1]
lines = [l.strip() for l in re.findall(r"^koala exec hermes -- hermes config set .*$", text, re.M)]
at = vm_create.index("--image") + 1
subs = {"image.reference": [vm_create[at], image]}
vm_create[at] = image
at = vm_create.index("--publish") + 1
host_port, guest_port = (int(x) for x in vm_create[at].split(":"))
probe = socket.socket()
try:
    probe.bind(("127.0.0.1", host_port)); port = host_port
except OSError:
    probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
probe.close()
if port != host_port:
    subs["publish.hostPort"] = [host_port, port]
vm_create[at] = f"{port}:{guest_port}"
grant = vm_create[vm_create.index("--broker") + 1].split("=")[0]
subs["policyCreate.appended"] = [None, f"--credential {account} --value-stdin --origin https://127.0.0.1:PORT "
                                       "--tls-pin LEAF (the stand-in)"]
open(f"{run}/policy-create.txt", "w").write(creates[0] + "\n")
open(f"{run}/template-create.txt", "w").write(templates[0] + "\n")
subs["templateCreate.appended"] = [None, "--set image=PINNED --set origin=https://127.0.0.1:PORT --set tls-pin=LEAF "
                                         "--set credential=CANARY [--set port=FREE] --value-stdin --yes (the stand-in)"]
open(f"{run}/vm-create.txt", "w").write(" ".join(vm_create[1:]) + "\n")
open(f"{run}/config-set.txt", "w").write("\n".join(lines) + "\n")
for name, value in (("model", model), ("host-port", str(port)), ("policy-name", policy_name),
                    ("grant", grant)):
    open(f"{run}/{name}", "w").write(value)
json.dump({"substitutions": subs, "configSetLines": lines, "policyCreateLine": creates[0], "model": model,
           "vmCreateLine": vm_creates[0], "templateCreateLine": templates[0]},
          open(f"{evidence}/guide-substitutions.json", "w"), indent=1)
PY
cp "$RUN/vm-create.txt" "$RUN/config-set.txt" "$RUN/policy-create.txt" "$RUN/template-create.txt" "$EVIDENCE/cases/"
# W11: scripted editors for `koala edit` (the page's keys-in-the-VM path, and back).
cat >"$RUN/editor.py" <<'EDITOR'
import json, sys
action, path = sys.argv[1], sys.argv[2]
document = json.load(open(path))
network = document["spec"]["network"]
if action == "online":
    network["internet"] = True; network["allow"] = []
elif action == "back":
    network["internet"] = False; network["allow"] = [{"kind": "broker", "name": "openai", "policy": "hermes-openai"}]
elif action == "invalid":
    document["spec"]["surprise"] = True
json.dump(document, open(path, "w"), indent=2)
EDITOR
MODEL="$(cat "$RUN/model")"; HOSTPORT="$(cat "$RUN/host-port")"; POLICY="$(cat "$RUN/policy-name")"
BROKER_HOST="$(cat "$RUN/grant").broker.koala.internal"

# The stand-in model, on TLS, pinned by its own leaf in the policy.
python3 "$SCRIPT_DIR/b01a3_model.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" "$MODEL" >"$EVIDENCE/broker/upstream.log" 2>&1 &
MODEL_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
UPSTREAM_PORT="$(cat "$RUN/upstream.port")"
read -r -a CREATE <<<"$(sed 's/^koala //' "$RUN/policy-create.txt")"
TEST_FLAGS=(--credential "$ACCOUNT" --origin "https://127.0.0.1:$UPSTREAM_PORT" --tls-pin "$PIN")

# The canary credential: random, in a private file (never argv).
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("b3" + secrets.token_hex(20))' "$PRIV/canary"
chmod 600 "$PRIV/canary"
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
gx() {  # NAME SCRIPT: a shell command in the VM, as the image's user
  set +e; K exec hermes -- /bin/sh -c "$2" </dev/null >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
  echo $? >"$EVIDENCE/guest/$1.exit"; set -e
}
health() {  # NAME: wait up to 300 s for the gateway on the published port
  local t0; t0="$(date +%s)"
  for _ in $(seq 300); do
    if curl -s -m 2 "http://127.0.0.1:$HOSTPORT/health" >"$EVIDENCE/cases/$1.out" 2>/dev/null \
      && grep -q '"status": "ok"' "$EVIDENCE/cases/$1.out"; then break; fi
    sleep 1
  done
  echo $(( $(date +%s) - t0 )) >"$EVIDENCE/cases/$1.seconds"
}
chat() {  # NAME CONTENT [KEYFILE]: the page's gateway request, from the Mac
  local auth=()
  [[ -n "${3:-}" ]] && auth=(-H "Authorization: Bearer $(cat "$3")")
  set +e
  curl -s -m 180 -o "$EVIDENCE/cases/$1.out" -w '%{http_code}' ${auth[@]+"${auth[@]}"} -H 'Content-Type: application/json' \
    -d "{\"model\": \"hermes-agent\", \"messages\": [{\"role\": \"user\", \"content\": \"$2\"}]}" \
    "http://127.0.0.1:$HOSTPORT/v1/chat/completions" >"$EVIDENCE/cases/$1.http" 2>"$EVIDENCE/cases/$1.err"
  echo $? >"$EVIDENCE/cases/$1.exit"; set -e
}
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
# The page's policy step (B01B1): one `koala policy create`, which also
# stores the key, here the canary from a private file on stdin.
kcase policy-templates -- policy templates --json
kcase policy-print -- "${CREATE[@]}" "${TEST_FLAGS[@]}" --print
if [[ "$MODE" == template ]]; then
  # W14: the page's quick way, with the test substitutions as parameters.
  read -r -a TEMPLATE_CREATE <<<"$(sed 's/^koala //' "$RUN/template-create.txt")"
  TEMPLATE_FLAGS=(--set "image=$IMAGE" --set "origin=https://127.0.0.1:$UPSTREAM_PORT" --set "tls-pin=$PIN"
                  --set "credential=$ACCOUNT")
  [[ "$HOSTPORT" != 8642 ]] && TEMPLATE_FLAGS+=(--set "port=$HOSTPORT")
  kcase template-list -- template list --json
  kcase template-inspect -- template inspect hermes
  # Refusals first; none may change anything. Without --yes and with no
  # terminal (a new session has none), it must refuse after the plan.
  set +e
  python3 -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$KOALA" --socket "$SOCK" \
    "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" --value-stdin <"$PRIV/canary" \
    >"$EVIDENCE/cases/template-no-yes.out" 2>"$EVIDENCE/cases/template-no-yes.err"
  echo $? >"$EVIDENCE/cases/template-no-yes.exit"; set -e
  # On a terminal (script(1) gives it a pseudo-terminal), it asks; `n` changes nothing.
  ANSWER_OUT="$EVIDENCE/cases/template-answer-no.out"
  set +e
  { for _ in $(seq 240); do grep -q 'Continue? \[y/N\]' "$ANSWER_OUT" 2>/dev/null && break; sleep 0.5; done
    printf 'n\n'; sleep 1; } | script -q /dev/null "$KOALA" --socket "$SOCK" "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" \
    >"$ANSWER_OUT" 2>&1
  echo $? >"$EVIDENCE/cases/template-answer-no.exit"; set -e
  kcase template-bad-set -- "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" --set port=abc --yes
  kcase template-unknown-set -- "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" --set surprise=1 --yes
  kcase list-after-refusals -- list --json
  kcase volumes-after-refusals -- volume list --json
  kcase policies-after-refusals -- policy list --json
  kcase credential-after-refusals -- credential inspect "$ACCOUNT"
  CANARY_MADE=1
  date +%s >"$EVIDENCE/cases/template-create.began"
  set +e; K "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" --value-stdin --yes <"$PRIV/canary" \
    >"$EVIDENCE/cases/template-create.out" 2>"$EVIDENCE/cases/template-create.err"
  echo $? >"$EVIDENCE/cases/template-create.exit"; set -e
  date +%s >"$EVIDENCE/cases/template-create.ended"
  security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-during.txt"
  kcase template-create-again -- "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" --yes
else
  CANARY_MADE=1
  set +e; K "${CREATE[@]}" "${TEST_FLAGS[@]}" --value-stdin --json <"$PRIV/canary" \
    >"$EVIDENCE/cases/policy-create.out" 2>"$EVIDENCE/cases/policy-create.err"
  echo $? >"$EVIDENCE/cases/policy-create.exit"; set -e
  security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-during.txt"
fi
kcase policy-create-again -- "${CREATE[@]}" "${TEST_FLAGS[@]}"
kcase policy-inspect -- policy inspect "$POLICY" --json
kcase policy-inspect-human -- policy inspect "$POLICY"
cp "$EVIDENCE/cases/policy-inspect.out" "$EVIDENCE/broker/policy.json"
kcase policy-list -- policy list
kcase policy-list-json -- policy list --json
kcase policy-upgrade -- policy upgrade "$POLICY"
if [[ "$MODE" == guide ]]; then
  kcase volume-create -- volume create hermes-data --size 2GiB --wait
  read -r -a VM_CREATE <<<"$(cat "$RUN/vm-create.txt")"
  kcase create -- "${VM_CREATE[@]}"
  kcase inspect-created -- inspect hermes --json
  date +%s >"$EVIDENCE/cases/start-1.began"
  kcase start-1 -- start hermes --wait --timeout 1800
  date +%s >"$EVIDENCE/cases/start-1.ended"
  kcase image-list -- image list --json
  health health-1
else
  kcase inspect-created -- inspect hermes --json
  kcase image-list -- image list --json
  # A stored policy that differs is refused, changing nothing.
  kcase diff-policy -- policy create w14-diff-openai --template openai --model other-model --credential "$ACCOUNT"
  kcase template-policy-differs -- create w14-diff --template hermes --set "credential=$ACCOUNT" --yes
  kcase list-after-differs -- list --json
  kcase volumes-after-differs -- volume list --json
  kcase diff-policy-rm -- policy rm w14-diff-openai
  # A template file that uses a policy and a volume it doesn't make: the
  # plan names them as the user's own (no terminal, no --yes: it stops there).
  cat >"$RUN/w14-foreign.json" <<'TEMPLATE'
{"format": 1, "name": "w14-foreign", "version": 1, "description": "Uses what it does not make (W14 test)",
 "vm": {"mode": "service", "image": {"kind": "oci", "reference": "docker.io/library/alpine:3", "platform": "linux/arm64"},
        "process": {"arguments": ["sleep", "3600"]},
        "network": {"internet": false, "allow": [{"kind": "broker", "name": "openai", "policy": "hermes-openai"}],
                    "publish": []},
        "volumes": [{"name": "hermes-data", "destination": "/data", "readOnly": true}]}}
TEMPLATE
  cp "$RUN/w14-foreign.json" "$EVIDENCE/cases/w14-foreign.json"
  set +e
  python3 -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$KOALA" --socket "$SOCK" \
    create w14-foreign --template "$RUN/w14-foreign.json" </dev/null \
    >"$EVIDENCE/cases/template-foreign.out" 2>"$EVIDENCE/cases/template-foreign.err"
  echo $? >"$EVIDENCE/cases/template-foreign.exit"; set -e
  kcase list-after-foreign -- list --json
fi

# --- M3 on the real image (AC4), and the guest's view of the grant (AC2).
gx whoami 'id -un; echo "HOME=$HOME"'
set +e; K exec --user hermes hermes -- /bin/sh -c 'id -un; echo "HOME=$HOME"' </dev/null \
  >"$EVIDENCE/guest/whoami-hermes.out" 2>"$EVIDENCE/guest/whoami-hermes.err"
echo $? >"$EVIDENCE/guest/whoami-hermes.exit"; set -e
gx env 'echo "OPENAI_API_KEY=$OPENAI_API_KEY"; echo "OPENAI_BASE_URL=$OPENAI_BASE_URL"'
# The page's key command; the key stays in a private file.
set +e; K exec hermes -- sed -n 's/^API_SERVER_KEY=//p' /opt/data/.env </dev/null >"$PRIV/gateway-key" 2>"$EVIDENCE/cases/read-key.err"
echo $? >"$EVIDENCE/cases/read-key.exit"; set -e
tr -d '\n' <"$PRIV/gateway-key" >"$PRIV/gateway-key.1"; mv "$PRIV/gateway-key.1" "$PRIV/gateway-key"
[[ -s "$PRIV/gateway-key" ]] && echo "read $(wc -c <"$PRIV/gateway-key" | tr -d ' ') bytes" >"$EVIDENCE/cases/read-key.out"
if [[ "$MODE" == guide ]]; then
  chat before-config "Hello" "$PRIV/gateway-key"

  # --- The page's configuration, then a restart.
  N=0
  while IFS= read -r line; do
    N=$((N + 1)); read -r -a argv <<<"${line#koala }"
    kcase "config-set-$N" -- "${argv[@]}"
  done <"$RUN/config-set.txt"
  gx config-owner 'stat -c "%U %G %a" /opt/data/config.yaml'
  kcase stop-1 -- stop hermes --wait --timeout 300
  kcase start-2 -- start hermes --wait --timeout 600
else
  # The template ran the same four lines, then restarted the VM.
  gx config-owner 'stat -c "%U %G %a" /opt/data/config.yaml'
  gx config-values 'grep -E "^ *(provider|base_url|default|api_key):" /opt/data/config.yaml'
fi
health health-2
# W12: the readable views, from the real manager.
kcase inspect-human-running -- inspect hermes
kcase stats-human -- stats hermes
kcase credential-inspect-human -- credential inspect "$ACCOUNT"
kcase system-info -- system info
kcase exec-result -- exec --result-file "$EVIDENCE/cases/exec-result.json" hermes -- /bin/true
EXECUTION="$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("executionId", ""))
except (OSError, ValueError): print("")' "$EVIDENCE/cases/exec-result.json")"
kcase execution-inspect-human -- execution inspect "${EXECUTION:-missing}"

# --- Internet off: no direct way out (AC3).
gx internet-off "ns=\$(sed -n 's/^nameserver //p' /etc/resolv.conf | head -1); echo nameserver=\$ns; \
  for t in https://example.com https://1.1.1.1 https://api.openai.com/v1/models https://\$ns:$UPSTREAM_PORT/v1/models; do \
    curl -sS -k -m 8 -o /dev/null \"\$t\" 2>/dev/null; echo \"\$t exit=\$?\"; done"

# --- Hermes at work, under a capture of the guest NIC (AC1, AC2).
kcase cp-probe -- cp "$RUN/koala-s03b-probe" hermes:/tmp/koala-probe
gx probe-chmod 'chmod 755 /tmp/koala-probe && rm -f /tmp/koala-capture.stop /tmp/koala-tool.txt'
K exec hermes -- /tmp/koala-probe capture eth0 /tmp/koala-capture.pcap /tmp/koala-capture.stop \
  >"$EVIDENCE/guest/capture.out" 2>"$EVIDENCE/guest/capture.err" </dev/null &
CAPTURE_PID=$!
sleep 2
MARK_CLI="m-b01a3-cli-$TAG"; MARK_API="m-b01a3-api-$TAG"; TOOL_TOKEN="t-b01a3-$TAG"
echo "$MARK_CLI $MARK_API $TOOL_TOKEN" >"$EVIDENCE/markers.txt"
kcase chat-q-page -- exec hermes -- hermes chat -q "Hello"
kcase chat-q -- exec hermes -- hermes chat -q "Hello $MARK_CLI"
curl -s "http://127.0.0.1:$HOSTPORT/health" >"$EVIDENCE/cases/health-page.out" 2>&1 || true
chat api-page "Hello" "$PRIV/gateway-key"
chat api-marker "Hello $MARK_API" "$PRIV/gateway-key"
chat api-tool "Please run KOALA_TOOL $TOOL_TOKEN" "$PRIV/gateway-key"
chat api-no-key "Hello"
gx tool-file 'cat /tmp/koala-tool.txt; stat -c "%U" /tmp/koala-tool.txt'
# Through the grant, outside the policy: another model, another path.
gx refuse-model "curl -sS -m 20 -o /dev/null -w 'http=%{http_code}' -H 'Content-Type: application/json' \
  -d '{\"model\": \"other-model\", \"messages\": [{\"role\": \"user\", \"content\": \"refused\"}]}' \
  http://$BROKER_HOST/v1/chat/completions"
gx refuse-path "curl -sS -m 20 -o /dev/null -w 'http=%{http_code}' -H 'Content-Type: application/json' \
  -d '{\"model\": \"$MODEL\", \"input\": \"refused\"}' http://$BROKER_HOST/v1/embeddings"
# The page's troubleshooting row: a model the policy does not pin, through Hermes.
kcase chat-q-other-model -- exec hermes -- hermes chat -q "Hello" -m other-model
kcase policy-status -- policy status --json
gx capture-stop 'touch /tmp/koala-capture.stop && sleep 2 && ls -l /tmp/koala-capture.pcap'
wait "$CAPTURE_PID" || true; CAPTURE_PID=""
kcase cp-capture -- cp hermes:/tmp/koala-capture.pcap "$EVIDENCE/guest/hermes-eth0.pcap"
kcase logs -- logs hermes

# --- The page's other paths: keys in the VM (internet on), then GRANT_REQUIRED.
kcase edit-running -- edit hermes
kcase stop-2 -- stop hermes --wait --timeout 300
EDITOR=true kcase edit-unchanged -- edit hermes --wait
EDITOR="python3 $RUN/editor.py invalid" kcase edit-invalid -- edit hermes --wait
KEPT="$(sed -n 's/^the edit is kept in \(.*\); to apply it later.*/\1/p' "$EVIDENCE/cases/edit-invalid.err")"
{ [[ -n "$KEPT" && -f "$KEPT" ]] && stat -f '%Lp' "$KEPT" "$(dirname "$KEPT")" && rm -rf "$(dirname "$KEPT")"; } \
  >"$EVIDENCE/cases/edit-invalid-kept.txt" 2>&1 || true
EDITOR="python3 $RUN/editor.py online" kcase edit-online -- edit hermes --wait
kcase start-online -- start hermes --wait --timeout 600
health health-online
gx internet-on 'curl -sS -m 15 -o /dev/null -w "http=%{http_code}" https://example.com'
kcase stop-online -- stop hermes --wait --timeout 300
EDITOR="python3 $RUN/editor.py back" kcase edit-back -- edit hermes --wait
kcase policy-disable -- policy disable "$POLICY"
kcase start-disabled -- start hermes --wait --timeout 300
kcase inspect-human-failed -- inspect hermes
kcase policy-enable -- policy enable "$POLICY"
kcase stop-final -- stop hermes --wait --timeout 300
kcase inspect-final -- inspect hermes --json

if [[ "$MODE" == template ]]; then
  # W14: a template whose setup fails stops, reports, and leaves its VM.
  cat >"$RUN/w14-fail.json" <<'TEMPLATE'
{"format": 1, "name": "w14-fail", "version": 1, "description": "A setup that fails (W14 test)",
 "vm": {"mode": "service", "image": {"kind": "oci", "reference": "docker.io/library/alpine:3", "platform": "linux/arm64"},
        "process": {"arguments": ["sleep", "3600"]}, "network": {"internet": false, "allow": [], "publish": []}},
 "setup": {"ready": {"command": ["true"], "timeoutSeconds": 120},
           "commands": [{"command": ["true"]}, {"command": ["sh", "-c", "echo setup-output-w14; exit 3"]},
                        {"command": ["echo", "never"]}]}}
TEMPLATE
  cp "$RUN/w14-fail.json" "$EVIDENCE/cases/w14-fail.json"
  kcase fail-setup -- create w14-fail --template "$RUN/w14-fail.json" --yes --timeout 600
  kcase fail-inspect -- inspect w14-fail --json
  kcase fail-stop -- stop w14-fail --wait --timeout 300
  kcase fail-rm -- rm w14-fail --wait --timeout 300
  # Remove the VM, and run the page's command again: it reuses the stored
  # key, the identical policy and the volume with its data.
  kcase rm-for-recreate -- rm hermes --wait --timeout 300
  kcase template-recreate -- "${TEMPLATE_CREATE[@]}" "${TEMPLATE_FLAGS[@]}" --yes --timeout 1200
  health health-recreate
  gx marker-after-recreate 'ls /opt/data/config.yaml /opt/data/.env'
  kcase stop-recreated -- stop hermes --wait --timeout 300
fi

# --- Teardown, then the canary scan (before the keychain item is deleted).
ps -axww -o args >"$RUN/ps.txt"
cp "$STATE_ROOT/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null || true
cp "$STATE_ROOT/broker/broker.stderr.log" "$EVIDENCE/broker/broker.stderr.log" 2>/dev/null || true
find "$HOME/Library/Logs/DiagnosticReports" -newer "$EVIDENCE/started-epoch.txt" \( -name 'koala*' -o -name '*broker*' \) \
  >"$EVIDENCE/crash-reports.txt" 2>/dev/null || true
CANARY_FILE="$PRIV/canary" python3 "$SCRIPT_DIR/validate_b01a3.py" scan "$EVIDENCE" "$RUN/roots" "$RUN/rt" "$RUN/ps.txt" \
  "$EVIDENCE/crash-reports.txt" >"$EVIDENCE/canary-scan.json"
kcase credential-rm -- credential rm "$ACCOUNT"
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 && echo present >"$EVIDENCE/keychain-after-rm.txt" \
  || echo absent >"$EVIDENCE/keychain-after-rm.txt"
kcase rm -- rm hermes --wait --timeout 300
kcase volume-rm -- volume rm hermes-data
kcase policy-rm -- policy rm "$POLICY"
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
python3 "$SCRIPT_DIR/validate_b01a3.py" check "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
