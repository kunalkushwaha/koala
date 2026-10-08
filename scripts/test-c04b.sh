#!/bin/bash
# C04B: anonymous pulls from public registries on the launchd manager.
# A lean runtime is installed with R01B/R01C tooling (a throwaway key). Then:
# the fixture's challenging public repository without a login (pinned leaf),
# a private repository refused without a login, a revoked anonymous token
# refreshed; and (manager restarted without a pin) real pulls from Docker
# Hub and ghcr.io and a lean VM from the Docker Hub image.
#   KOALA_C04B_RUNTIME_BUILD  the R01A output (default: the newest passing one)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/c04b/evidence/$STAMP"
BUILD="${KOALA_C04B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-c04b-${TOKEN:0:8}"
RUNTIME_BUILD="${KOALA_C04B_RUNTIME_BUILD:-$(grep -l "R01A validation passed" "$ROOT"/.artifacts/runtime/*/validator.txt | xargs ls -dt | head -1 | xargs dirname)}"
mkdir -p "$EVIDENCE/cases" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/c04b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/c04b/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
KEYCHAIN="$RUN/release-test.keychain-db"
INSTALLED=""; REGISTRY_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for product in koala-manager koala koala-image-extractor koala-runtime; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; TOOL="$RUN/koala-runtime"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-runtime" "$TOOL"
codesign --force --sign - --identifier dev.koala.manager --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.runtime-tool "$TOOL"
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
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

# A lean runtime installation (throwaway key).
security create-keychain -p "$TOKEN" "$KEYCHAIN" && security unlock-keychain -p "$TOKEN" "$KEYCHAIN"
"$TOOL" key create --key-id c04b-test --keychain "$KEYCHAIN" >"$RUN/trust.json"
"$TOOL" bundle --runtime-build "$RUNTIME_BUILD" --version "0.1.0-c04b" --key-id c04b-test --keychain "$KEYCHAIN" \
  --output "$RUN/release" --repo "$ROOT" --profiles lean >"$EVIDENCE/bundle.json"
mkdir -p "$RUN/roots"
"$TOOL" import --release "$RUN/release" --trust "$RUN/trust.json" --artifact-root "$RUN/roots/artifacts" \
  --state-root "$RUN/roots/state" >"$EVIDENCE/import.json"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" --key "$RUN/key.pem" \
  --busybox "$RUNTIME_BUILD/guest-tools/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  --fault-file "$RUN/fault" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
SOCK="$RUN/sock/manager.sock"

install_manager() {  # PIN-OR-EMPTY
  python3 - "$EVIDENCE/import.json" "$RUN" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor" "$1" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$RUN/manager.json" <<'PY'
import json, sys
imported, run, sock, extractor, pin, helper, out = sys.argv[1:8]
config = {"schemaVersion": 1, "stateRoot": f"{run}/roots/state", "storageRoot": f"{run}/roots/storage",
          "runtimeRoot": f"{run}/rt", "artifactRoot": f"{run}/roots/artifacts", "scratchRoot": f"{run}/roots/scratch",
          "socket": sock, "workerCodeIdentifier": "dev.koala.manager", "imageExtractor": extractor,
          "networkHelper": helper}
if pin: config["registryLeafSHA256"] = pin
config.update(json.load(open(imported))["configuration"])
json.dump(config, open(out, "w"), indent=2, sort_keys=True)
PY
  python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" <<'PY'
import plistlib, sys
plist, manager, config, log = sys.argv[1:5]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log}, handle)
PY
  chmod 644 "$PLIST"; launchctl bootstrap "gui/$(id -u)" "$PLIST"; INSTALLED=1
}
kcase() {
  local name="$1"; shift
  set +e; "$KOALA" --socket "$SOCK" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}

# 1. Fixture (pinned): anonymous public pull, private refused, token refresh.
install_manager "$PIN"
kcase system-start system start --timeout 120
kcase public-pull image pull "$REGISTRY/public/busybox:v1" --wait --timeout 300
kcase private-refused image pull "$REGISTRY/private/busybox:v1" --wait --timeout 300
echo 1 >"$RUN/fault"   # revoke the cached anonymous token (generation 0)
kcase public-pull-refreshed image pull "$REGISTRY/public/busybox:v1" --wait --timeout 300
kcase system-stop-1 system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""

# 2. Real network (no pin): Docker Hub and ghcr.io without a login, and a VM.
install_manager ""
kcase system-start-2 system start --timeout 120
for _ in $(seq 300); do [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 1 ]] && break; sleep 1; done
kcase hub-pull image pull docker.io/library/busybox:latest --wait --timeout 600
kcase ghcr-pull image pull ghcr.io/linuxcontainers/alpine:3.20 --wait --timeout 600
kcase hub-run run --image docker.io/library/busybox:latest -- /bin/sh -c 'echo hub-ok; busybox | head -1'
# A job's VM is removed asynchronously after it stops: wait up to 120 s.
for _ in $(seq 240); do
  "$KOALA" --socket "$SOCK" list --json 2>/dev/null | grep -q '"items" *: *\[ *\]' && break; sleep 0.5
done
kcase list-final list --json
kcase system-stop-2 system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true

python3 "$SCRIPT_DIR/validate_c04b.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_C04B_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
