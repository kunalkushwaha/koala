#!/bin/bash
# W14B: `koala create NAME --template T --internet | --no-internet` on a real
# development manager, run directly (the user's installed manager keeps
# dev.koala.manager), with a local test registry. Two template files (one
# with the internet off, one with no network, so on), three creates with
# and without the flags, and a probe in each VM: DNS and an HTTP fetch from
# an internet host. The built-in hermes template's plan is printed and
# refused at the confirmation (no terminal), so nothing is made for it.
# The validator prints one PASS/FAIL line per check and a RESULT line.
#   scripts/test-w14b.sh          the run, then the full swift test
#   KOALA_W14B_FAST=1 ...         the run only (iteration)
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
EVIDENCE="$ROOT/.artifacts/w14b/evidence/$STAMP"
BUILD="${KOALA_W14B_BUILD:-$ROOT/.artifacts/w14b-build}"
RUN="/tmp/koala-w14b-${TOKEN:0:8}"
PROBE_HOST="${KOALA_W14B_PROBE_HOST:-example.com}"
mkdir -p "$EVIDENCE/cli" "$EVIDENCE/templates" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w14b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w14b/swiftpm-module-cache"
REGISTRY_PID=""; MANAGER_PID=""
cleanup() {
  # The network helpers' stderr logs, wherever the manager put them, for a failed probe.
  mkdir -p "$EVIDENCE/network-logs"
  find "$RUN" -name '*.stderr.log' -exec cp {} "$EVIDENCE/network-logs/" \; 2>/dev/null || true
  [[ -n "$MANAGER_PID" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -9 -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaBroker.app" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
# Leaked workers from other runs hold RAM and fail admission.
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-before.txt" || true
# The probe needs this Mac's own internet: record it, so a failure there isn't read as the VM's.
set +e
curl -s -o /dev/null -m 10 -w '%{http_code}\n' "http://$PROBE_HOST/" >"$EVIDENCE/host-probe.txt" 2>&1
echo "exit $?" >>"$EVIDENCE/host-probe.txt"
set -e

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor koala-broker; do
  swift build --build-system native --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/w14b/go-cache" GOMODCACHE="$ROOT/.artifacts/w14b/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/versions/0.0.0-test/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
mkdir -p "$RUN/versions/0.0.0-test"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
# `create --template` reads the broker's policies before its plan (W14).
cp "$REL/koala-broker" "$RUN/koala-broker"
bash "$ROOT/scripts/koala-broker-app.sh" "$RUN/koala-broker" "$RUN/KoalaBroker.app"
BROKER_BIN="$RUN/KoalaBroker.app/Contents/MacOS/koala-broker"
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
# The guest's exec-status helper: the validated guest tools' copy.
cp "${KOALA_W14B_HELPER:-$TOOLS/koala-exec-status}" "$RUN/helper"
shasum -a 256 "$RUN/helper" >"$EVIDENCE/guest-helper.txt"
# Lean guests only: check the F08 runtime rather than rebuild it.
"$F08_TOOL" validate --artifact-dir "$F08" >"$EVIDENCE/f08-validate.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$BROKER_BIN" <<'PY'
import json, sys
path, pin, helper, broker = sys.argv[1:5]
config = json.load(open(path)); config["registryLeafSHA256"] = pin; config["networkHelper"] = helper
config["brokerHelper"] = broker
json.dump(config, open(path, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# Two template files: "closed" has the internet off; "open" has no network,
# so the internet is on. Each runs busybox sleep as a service.
python3 - "$RUN" "$REGISTRY" <<'PY'
import json, sys
run, registry = sys.argv[1:3]
def template(name, network):
    vm = {"mode": "service", "profile": "lean",
          "image": {"kind": "oci", "reference": f"{registry}/tools/busybox:v1", "platform": "linux/arm64"},
          "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
          "process": {"arguments": ["/bin/busybox", "sleep", "3600"]}}
    if network is not None:
        vm["network"] = network
    document = {"format": 1, "name": name, "version": 1, "description": f"W14B test: {name}", "vm": vm}
    with open(f"{run}/{name}.json", "w") as out:
        json.dump(document, out, indent=2, sort_keys=True)
template("closed", {"internet": False, "allow": [], "publish": []})
template("open", None)
PY
cp "$RUN/closed.json" "$RUN/open.json" "$EVIDENCE/templates/"

start_manager() {
  "$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && return 0; sleep 0.5; done
  echo "manager not ready" >&2; return 1
}
stop_manager() {
  [[ -n "$MANAGER_PID" ]] || return 0
  kill -TERM "$MANAGER_PID" 2>/dev/null || true; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
  rm -f "$SOCK"
}
cli() {  # NAME ARGS...: the real CLI, with a private home; stdin from /dev/null (no terminal)
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" \
    </dev/null >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
cli_notty() {  # NAME ARGS...: as cli, in a new session with no controlling terminal (no /dev/tty)
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" python3 -I -c \
    'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$KOALA" --socket "$SOCK" "$@" \
    </dev/null >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
probe() {  # VM: DNS and an HTTP fetch from an internet host, inside the VM
  cli "probe-dns-$1" exec "$1" -- /bin/busybox nslookup "$PROBE_HOST"
  cli "probe-http-$1" exec "$1" -- /bin/busybox wget -q -T 10 -O /dev/null "http://$PROBE_HOST/"
}
wait_pressure() {  # admission refuses new VMs under memory pressure
  for _ in $(seq 120); do [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 1 ]] && return 0; sleep 1; done
}

# The help and usage errors need no manager.
cli help create --help
cli refuse-both create x --template "$RUN/closed.json" --internet --no-internet
cli refuse-image create x --image alpine --internet
cli refuse-file create -f "$RUN/closed.json" --internet
cli refuse-run run --image alpine --internet -- true
cli refuse-inspect template inspect hermes --internet

start_manager
# The built-in hermes template's plan, with --internet: refused at the
# confirmation, so nothing is made (no key is asked for: --value-stdin).
cli_notty hermes-plan create hermes --template hermes --internet --value-stdin
cli list-after-hermes --json list
cli policies-after-hermes --json policy list
cli volumes-after-hermes --json volume list

wait_pressure
# 1. closed + --internet: on.
cli create-closed-on create closed-on --template "$RUN/closed.json" --internet --yes --timeout 300
probe closed-on
cli inspect-closed-on --json inspect closed-on
cli stop-closed-on stop closed-on --wait --timeout 300
wait_pressure
# 2. closed, no flag: off (the control).
cli create-closed create closed --template "$RUN/closed.json" --yes --timeout 300
probe closed
cli inspect-closed --json inspect closed
cli stop-closed stop closed --wait --timeout 300
wait_pressure
# 3. open + --no-internet: off.
cli create-open-off create open-off --template "$RUN/open.json" --no-internet --yes --timeout 300
probe open-off
cli inspect-open-off --json inspect open-off
cli stop-open-off stop open-off --wait --timeout 300
wait_pressure
# 4. open, no flag: on (the control: this run's VMs can reach the internet at all).
cli create-open create open --template "$RUN/open.json" --yes --timeout 300
probe open
cli inspect-open --json inspect open
cli stop-open stop open --wait --timeout 300

stop_manager
# The broker exits when the manager's control socket closes; allow 10 s.
for _ in $(seq 20); do pgrep -f -- "$BROKER_BIN" >/dev/null || break; sleep 0.5; done
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-after.txt" || true
pgrep -fl -- "$BROKER_BIN" >>"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_w14b.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"; [[ -n "${KOALA_W14B_FAST:-}" ]] && exit 0
swift test --build-system native --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w14b.sh"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
