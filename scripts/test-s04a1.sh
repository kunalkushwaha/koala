#!/bin/bash
# S04A1: crash the real koala-manager at each durable step, with real lean
# VMs, then check recovery. The binaries are built with -D KOALA_FAULT_POINTS
# into their own scratch path (no release product ever has fault points). The
# manager runs under launchd with its own label, dev.koala.s04a1.TAG, so the
# user's own dev.koala.manager is never touched. A healthy control VM runs
# through every case. See docs/tasks/S04A1.md; S04A2A runs the same harness
# with its own manifest (worker points, full VMs; scripts/test-s04a2a.sh).
# S04A2B1: a manifest with "registry": "fixture" runs offline, against the
# local TLS registry fixture, pinned by its leaf certificate.
#   test-s04a1.sh [--manifest FILE] [POINT...]   (default: every case in the manifest)
#   KOALA_S04A1_BUILD  the SwiftPM scratch path (default .artifacts/s04a/build)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
MANIFEST="$SCRIPT_DIR/fixtures/s04a1-points.json"
if [[ "${1:-}" == "--manifest" ]]; then MANIFEST="$(CDPATH= cd -- "$(dirname -- "$2")" && pwd)/$(basename -- "$2")"; shift 2; fi
TASK="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["task"].lower())' "$MANIFEST")"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"; TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TAG"
EVIDENCE="$ROOT/.artifacts/$TASK/evidence/$STAMP"
BUILD="${KOALA_S04A1_BUILD:-$ROOT/.artifacts/s04a/build}"
RUN="/tmp/koala-$TASK-$TAG"          # short: worker socket paths live under it
LABEL="dev.koala.$TASK.$TAG"
SERVICE="gui/$(id -u)/$LABEL"
PLIST="$RUN/$LABEL.plist"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VMs)" >&2; exit 1
fi
mkdir -p "$EVIDENCE" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
cp "$MANIFEST" "$EVIDENCE/manifest.json"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s04a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s04a/swiftpm-module-cache"
echo "evidence: $EVIDENCE"
LOADED=""
cleanup() {
  if [[ -n "$LOADED" ]]; then
    launchctl bootout "$SERVICE" >/dev/null 2>&1 || true
  fi
  # This run's own processes only: everything lives under $RUN.
  pkill -f -- "$RUN/" >/dev/null 2>&1 || true
  sleep 1
  pgrep -fl -- "$RUN/" >"$EVIDENCE/processes-after-cleanup.txt" 2>/dev/null || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; pmset -g batt | head -2; } >"$EVIDENCE/toolchain.txt" 2>&1

# --- Build, with fault points: the manager, the fixture that prepares it, the extractor.
for product in koala-manager koala-job-volume-success-fixture koala-image-extractor koala koala-broker; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" -Xswiftc -DKOALA_FAULT_POINTS 2>&1 | tail -1 >>"$EVIDENCE/build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
MANAGER="$RUN/koala-manager"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
cp "$REL/koala" "$RUN/koala"   # S04A2B1: the real CLI, for what a person sees
strings "$MANAGER" | grep -c KOALA_FAULT_FILE >"$EVIDENCE/manager-has-fault-points.txt" || true
strings "$REL/koala-image-extractor" | grep -c KOALA_FAULT_POINT >"$EVIDENCE/extractor-has-fault-points.txt" || true
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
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
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -tags koalafaults -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
# S04A2B3a: koala-net's points exist only with -tags koalafaults (release passes none).
strings "$RUN/koala-net" | grep -c KOALA_FAULT_POINT >"$EVIDENCE/net-has-fault-points.txt" || true
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app" >>"$EVIDENCE/build.txt" 2>&1
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-s04a1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-s04a1-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-s04a1-$TAG" koala-s04a1-guest-builder >/dev/null
docker cp "koala-s04a1-$TAG:/koala-exec-status" "$RUN/helper"
# S04A2B2: a manifest with `koala cp` cases needs the guest's transfer agent
# in the lean runtime (as W09A2B's harness puts it); others keep their runtime.
LEAN_SBIN=""
if python3 -c 'import json,sys;sys.exit(0 if any(c.get("scenario","").startswith("cp-") for c in json.load(open(sys.argv[1]))["cases"]) else 1)' "$MANIFEST"; then
  mkdir -p "$RUN/agents"; docker cp "koala-s04a1-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
  LEAN_SBIN="$RUN/agents/koala-transfer"
fi
docker rm -f "koala-s04a1-$TAG" >/dev/null
# MAC13: a full runtime given in KOALA_F08_ARTIFACTS is used as it is; only
# without one is F08's built here (it rebuilds a whole root, ~1.6 GB).
if [[ -z "${KOALA_F08_ARTIFACTS:-}" ]]; then
  "$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1
else
  echo "KOALA_F08_ARTIFACTS=$F08: not rebuilt" >"$EVIDENCE/prepare-f08.txt"
fi
swiftc -O -o "$RUN/identity" "$SCRIPT_DIR/fixtures/s04a1-identity.swift" 2>>"$EVIDENCE/build.txt"

# --- S04A2B1: the offline registry, if the manifest asks for it.
PIN=""
if [[ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("registry",""))' "$MANIFEST")" == fixture ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/registry-key.pem" -out "$RUN/registry-cert.pem" \
    -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
  PIN="$(openssl x509 -in "$RUN/registry-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
  PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/registry-cert.pem" \
    --key "$RUN/registry-key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" \
    --audit "$EVIDENCE/registry-audit.jsonl" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
  for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
  KOALA_S04A_REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
  export KOALA_S04A_REGISTRY
  echo "registry: $KOALA_S04A_REGISTRY (pinned)"
fi
export KOALA_S04A_EXTRACTOR="$APP/Contents/MacOS/koala-image-extractor" KOALA_S04A_CLI="$RUN/koala"
# S04A2B2: the host transfer helper with its own crash points, for `koala cp
# --transfer-helper` (owned by the user, in a 0700 directory).
cc -O2 -DKOALA_TRANSFER_FAULTS -o "$RUN/koala-transfer-faults" "$ROOT/Experiments/F08/Guest/koala-transfer.c"
chmod 700 "$RUN/koala-transfer-faults"
strings "$RUN/koala-transfer-faults" | grep -c KOALA_TRANSFER_FAULT >"$EVIDENCE/transfer-helper-has-faults.txt" || true
export KOALA_S04A_TRANSFER_HELPER="$RUN/koala-transfer-faults"

# --- S04A2B3b: for a manifest with broker cases, the fault-built koala-broker
# in its App Sandbox bundle, and B01A1's TLS upstream (no Keychain: the
# policy's auth scheme is none).
BROKER_APP=""
if python3 -c 'import json,sys;sys.exit(0 if any(c.get("scenario")=="broker" for c in json.load(open(sys.argv[1]))["cases"]) else 1)' "$MANIFEST"; then
  cp "$REL/koala-broker" "$RUN/koala-broker"
  bash "$ROOT/scripts/koala-broker-app.sh" "$RUN/koala-broker" "$RUN/KoalaBroker.app"
  BROKER_APP="$RUN/KoalaBroker.app/Contents/MacOS/koala-broker"
  strings "$BROKER_APP" | grep -c KOALA_FAULT_POINT >"$EVIDENCE/broker-has-fault-points.txt" || true
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/up-key.pem" -out "$RUN/up-cert.pem" \
    -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
  UP_PIN="$(openssl x509 -in "$RUN/up-cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
  python3 "$SCRIPT_DIR/b01a1_upstream.py" "$RUN/up-cert.pem" "$RUN/up-key.pem" "$RUN/upstream.port" \
    "$EVIDENCE/upstream-capture.jsonl" >"$EVIDENCE/upstream.log" 2>&1 &
  for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
fi

# --- The manager's roots and config, with the network helper.
PREPARE=("$FIXTURE")
[[ -z "$LEAN_SBIN" ]] || PREPARE=(env KOALA_FIXTURE_LEAN_SBIN="$LEAN_SBIN" "$FIXTURE")
"${PREPARE[@]}" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$RUN/sock/manager.sock" "$APP/Contents/MacOS/koala-image-extractor"
python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$PIN" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["networkHelper"] = sys.argv[2]
if sys.argv[3]:
    c["registryLeafSHA256"] = sys.argv[3]
else:
    c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
STATE_ROOT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["stateRoot"])' "$RUN/manager.json")"
if [[ -n "$BROKER_APP" ]]; then  # S04A2B3b: the broker and its one policy
  python3 - "$RUN/manager.json" "$BROKER_APP" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["brokerHelper"] = sys.argv[2]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
  mkdir -p -m 700 "$STATE_ROOT/broker/policies"
  python3 - "$STATE_ROOT/broker/policies/s04a-none.json" "https://127.0.0.1:$(cat "$RUN/upstream.port")" "$UP_PIN" <<'PY'
import json, os, sys
path, origin, pin = sys.argv[1:4]
policy = {"version": 1, "name": "s04a-none", "upstream": {"origin": origin, "tlsPinSHA256": pin},
  "auth": {"scheme": "none"},
  "rules": [{"method": "POST", "path": "/v1/chat/completions"}],
  "requestHeaders": ["content-type", "accept"], "responseHeaders": ["content-type"],
  "body": {"maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": {"model": ["model-a"]}},
  "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 4, "timeoutSeconds": 30, "idleSeconds": 10},
  "guestEnvironment": {}}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(policy, indent=1).encode()); os.close(fd)
PY
  cp "$STATE_ROOT/broker/policies/s04a-none.json" "$EVIDENCE/broker-policy.json"
fi
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# --- Its own launchd job, with the fault file.
echo '{}' >"$RUN/fault.json"
python3 - "$PLIST" "$LABEL" "$MANAGER" "$RUN/manager.json" "$RUN/fault.json" "$EVIDENCE/manager.log" <<'PY'
import plistlib, sys
plist, label, manager, config, fault, log = sys.argv[1:7]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": label, "ProgramArguments": [manager, "--config", config],
                   "EnvironmentVariables": {"KOALA_FAULT_FILE": fault},
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log, "StandardOutPath": log}, handle)
PY
launchctl bootstrap "gui/$(id -u)" "$PLIST"
LOADED=1
launchctl kickstart "$SERVICE"

python3 "$SCRIPT_DIR/s04a1_driver.py" "$RUN/manager.json" "$LABEL" "$EVIDENCE" "$RUN/identity" \
  "$MANIFEST" "$@" 2>&1 | tee "$EVIDENCE/driver.txt"
sqlite3 "$STATE_ROOT/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'" 2>>"$EVIDENCE/driver.txt" || true
cleanup; trap - EXIT INT TERM
python3 "$SCRIPT_DIR/validate_s04a1.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
