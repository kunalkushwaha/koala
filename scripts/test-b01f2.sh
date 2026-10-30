#!/bin/bash
# B01F2: `koala policy suggest` end to end on a development manager run
# directly (the user's installed manager keeps dev.koala.manager): a lean VM
# with internet off and one broker grant to a strict policy (auth none, so
# no keychain item) for a local TLS upstream, pinned by its own leaf. The
# guest's refused requests are kept by the App-Sandboxed koala-broker;
# `policy suggest` lists them (not in a terminal: nothing changes), then,
# through a pseudo-terminal, adds three and declines one; the guest's
# requests are then allowed, except the declined one. The validator prints
# one PASS/FAIL line per check and a RESULT line.
#   scripts/test-b01f2.sh          KOALA_B01F2_FAST=1 skips the trailing swift test
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
F08_TOOL="${KOALA_F08_TOOL:-$ROOT/.artifacts/f08/bin/koala-f08}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/b01f2/evidence/$STAMP"
BUILD="${KOALA_B01F2_BUILD:-$ROOT/.artifacts/b01f2/build}"
RUN="/tmp/koala-b01f2-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cli" "$EVIDENCE/guest" "$EVIDENCE/broker" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/b01f2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/b01f2/swiftpm-module-cache"
REGISTRY_PID=""; MANAGER_PID=""; UPSTREAM_PID=""
cleanup() {
  [[ -n "$MANAGER_PID" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  [[ -n "$UPSTREAM_PID" ]] && kill "$UPSTREAM_PID" >/dev/null 2>&1 || true
  pkill -9 -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-before.txt" || true

for product in koala-manager koala koala-broker koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/b01f2/go-cache" GOMODCACHE="$ROOT/.artifacts/b01f2/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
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
# The guest's exec-status helper, built as W08B2 does.
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-b01f2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-b01f2-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-b01f2-${TOKEN:0:8}" koala-b01f2-guest-builder >/dev/null
docker cp "koala-b01f2-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-b01f2-${TOKEN:0:8}" >/dev/null
"$F08_TOOL" validate --artifact-dir "$F08" >"$EVIDENCE/f08-validate.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
# The local registry (tools/busybox), as W17.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
# The upstream (B01A1's), pinned by its own self-signed leaf.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/b01a1_upstream.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/broker/upstream-capture.jsonl" >"$EVIDENCE/broker/upstream.log" 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$BROKER_BIN" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]
c["networkHelper"] = sys.argv[3]; c["brokerHelper"] = sys.argv[4]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
# The strict policy: chat completions with one model, nothing else.
python3 - "$RUN/policy.json" "$ORIGIN" "$PIN" <<'PY'
import json, sys
path, origin, pin = sys.argv[1:4]
json.dump({"version": 1, "name": "b01f2-strict", "upstream": {"origin": origin, "tlsPinSHA256": pin},
           "auth": {"scheme": "none"}, "rules": [{"method": "POST", "path": "/v1/chat/completions"}],
           "requestHeaders": ["content-type", "accept"], "responseHeaders": ["content-type"],
           "body": {"maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": {"model": ["model-a"]}},
           "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 4, "timeoutSeconds": 30, "idleSeconds": 10},
           "guestEnvironment": {"API_BASE": "http://{grant}.broker.koala.internal"}}, open(path, "w"), indent=1)
PY
cp "$RUN/policy.json" "$EVIDENCE/policy-before.json"

"$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
MANAGER_PID=$!
for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && break; sleep 0.5; done
cli() {  # NAME ARGS...: the real CLI, with a private home, stdin not a terminal
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" </dev/null \
    >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
gx() {  # NAME SCRIPT: a shell command in the VM (retries a transient 409)
  for _ in $(seq 20); do
    set +e
    HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" exec agent -- /bin/sh -c "$2" </dev/null \
      >"$EVIDENCE/guest/$1.out" 2>"$EVIDENCE/guest/$1.err"
    echo $? >"$EVIDENCE/guest/$1.exit"
    set -e
    grep -q "409 CONFLICT" "$EVIDENCE/guest/$1.err" || break
    sleep 0.5
  done
}
ask() {  # NAME METHOD PATH [BODY]: one request from the guest through the grant
  local data=""; [[ -n "${4:-}" ]] && data="--header 'Content-Type: application/json' --post-data '$4'"
  [[ "$2" == POST && -z "${4:-}" ]] && data="--header 'Content-Type: application/json' --post-data '{}'"
  gx "$1" "wget -q -T 15 -O - $data 'http://api.broker.koala.internal$3' 2>&1; echo \" exit=\$?\""
}
round() {  # PREFIX: the same requests, before and after the suggestions
  ask "$1-chat-a" POST /v1/chat/completions '{"model":"model-a","marker":"m-b01f2"}'
  ask "$1-embeddings" POST /v1/embeddings '{"input":"secret-body-text"}'
  ask "$1-embeddings-2" POST /v1/embeddings '{"input":"secret-body-text"}'
  ask "$1-models-limit" GET '/v1/models?limit=5'
  ask "$1-chat-b" POST /v1/chat/completions '{"model":"model-b"}'
  ask "$1-item-1234" GET /v1/items/1234
  ask "$1-item-5678" GET /v1/items/5678
}

cli policy-add policy add -f "$RUN/policy.json"
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"agent","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},"network":{"internet":false,"allow":[{"kind":"broker","name":"api","policy":"b01f2-strict"}],"publish":[]},"secrets":[]}}' \
  "$REGISTRY" >"$RUN/agent.json"
cli create create -f "$RUN/agent.json" --wait
cli start start agent --wait --timeout 300
cli suggest-empty policy suggest b01f2-strict

round before
pgrep -f -- "$BROKER_BIN" | head -1 >"$EVIDENCE/broker/pid-before.txt" || true
cli suggest-json --json policy suggest b01f2-strict
cli suggest-list policy suggest b01f2-strict
curl -s --unix-socket "$SOCK" http://koala/v1/broker/policies/b01f2-strict/refusals >"$EVIDENCE/refusals-api.json"
curl -s --unix-socket "$SOCK" http://koala/v1/broker/policies/b01f2-strict >"$EVIDENCE/policy-after-list.json"

# In a pseudo-terminal: yes to each, except the model.
python3 - "$KOALA" "$SOCK" "$RUN/home" "$EVIDENCE/cli/suggest-tty.out" <<'PY'
import os, pty, sys, time
koala, sock, home, out = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.environ["HOME"] = home; os.environ["CFFIXED_USER_HOME"] = home
    os.execv(koala, [koala, "--socket", sock, "policy", "suggest", "b01f2-strict"])
seen, buffer, deadline = b"", b"", time.time() + 120
while time.time() < deadline:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    seen += chunk; buffer += chunk
    if buffer.rstrip().endswith(b"[y/N]"):
        line = buffer.rsplit(b"\n", 1)[-1]
        os.write(fd, b"n\n" if b"model model-b" in line else b"y\n")
        buffer = b""
_, status = os.waitpid(pid, 0)
open(out, "wb").write(seen)
open(out.replace(".out", ".exit"), "w").write(str(os.waitstatus_to_exitcode(status)))
PY
curl -s --unix-socket "$SOCK" http://koala/v1/broker/policies/b01f2-strict >"$EVIDENCE/policy-after.json"
round after
cli suggest-after policy suggest b01f2-strict
cli test-embeddings policy test b01f2-strict POST /v1/embeddings
pgrep -f -- "$BROKER_BIN" | head -1 >"$EVIDENCE/broker/pid-after.txt" || true

cli stop stop agent --wait --timeout 120
cli rm rm agent
kill -TERM "$MANAGER_PID" 2>/dev/null || true; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
cp "$RUN/roots/state/broker/audit.jsonl" "$EVIDENCE/broker/audit.jsonl" 2>/dev/null \
  || find "$RUN/roots" -name audit.jsonl -path '*broker*' -exec cp {} "$EVIDENCE/broker/audit.jsonl" \; || true
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_b01f2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"
[[ -n "${KOALA_B01F2_FAST:-}" ]] && exit 0
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" --no-parallel 2>&1 \
  | tee "$EVIDENCE/full-swift-test.txt" | tail -3
