#!/bin/bash
# R01C: publish a lean-only signed release (test key, temporary keychain) to
# the push-capable registry fixture with a canary password on stdin, pull it
# back by digest, exercise the failure cases and an interrupted pull, then
# import it and run a lean VM on the launchd manager (a full VM is refused).
#   KOALA_R01C_RUNTIME_BUILD  the R01A output (default: the newest passing one)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r01c/evidence/$STAMP"
BUILD="${KOALA_R01C_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-r01c-${TOKEN:0:8}"
RUNTIME_BUILD="${KOALA_R01C_RUNTIME_BUILD:-$(grep -l "R01A validation passed" "$ROOT"/.artifacts/runtime/*/validator.txt | xargs ls -dt | head -1 | xargs dirname)}"
mkdir -p "$EVIDENCE/cases" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/r01c/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/r01c/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
KEYCHAIN="$RUN/release-test.keychain-db"
INSTALLED=""; REGISTRY_PID=""; PULL_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  [[ -n "$PULL_PID" ]] && kill "$PULL_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
echo "$RUNTIME_BUILD" >"$EVIDENCE/runtime-build.txt"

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

tool() {  # NAME ARGS...
  local name="$1"; shift
  set +e; "$TOOL" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}

# 1. A lean-only release signed with a test key.
KEYCHAIN_PASSWORD="$(uuidgen)"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN" && security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
tool key-create key create --key-id r01c-test --keychain "$KEYCHAIN"
cp "$EVIDENCE/cases/key-create.out" "$RUN/trust.json"; cp "$RUN/trust.json" "$EVIDENCE/trust.json"
tool bundle bundle --runtime-build "$RUNTIME_BUILD" --version "0.1.0-r01c.${TOKEN:0:8}" --key-id r01c-test \
  --keychain "$KEYCHAIN" --output "$RUN/release" --repo "$ROOT" --profiles lean
cp "$RUN/release/release.json" "$EVIDENCE/release.json"

# 2. The registry fixture with a canary push password (read from a file by
#    the fixture, given to koala-runtime on stdin only).
CANARY="r01c-canary-$(uuidgen)"
printf '%s' "$CANARY" >"$RUN/password"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" --key "$RUN/key.pem" \
  --busybox "$RUNTIME_BUILD/guest-tools/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  --password-file "$RUN/password" --fault-file "$RUN/fault" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"

# 3. Publish (the password only on stdin; process arguments sampled meanwhile).
set +e
"$TOOL" publish --release "$RUN/release" --trust "$RUN/trust.json" --repository "$REGISTRY/koala/runtime" \
  --tag "0.1.0-r01c" --username developer --password-stdin --pin-leaf-sha256 "$PIN" <"$RUN/password" \
  >"$EVIDENCE/cases/publish.out" 2>"$EVIDENCE/cases/publish.err" &
PUBLISH_PID=$!
: >"$RUN/ps.txt"; while kill -0 "$PUBLISH_PID" 2>/dev/null; do ps -axww -o args >>"$RUN/ps.txt"; sleep 0.2; done
wait "$PUBLISH_PID"; echo $? >"$EVIDENCE/cases/publish.exit"
set -e
REFERENCE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["reference"])' "$EVIDENCE/cases/publish.out")"
set +e
"$TOOL" publish --release "$RUN/release" --trust "$RUN/trust.json" --repository "$REGISTRY/koala/runtime" \
  --tag "0.1.0-r01c" --username developer --password-stdin --pin-leaf-sha256 "$PIN" <"$RUN/password" \
  >"$EVIDENCE/cases/publish-again.out" 2>"$EVIDENCE/cases/publish-again.err"; echo $? >"$EVIDENCE/cases/publish-again.exit"
set -e

# 4. Pull by digest and compare; then the failure cases.
tool pull pull --reference "$REFERENCE" --trust "$RUN/trust.json" --output "$RUN/pulled" --pin-leaf-sha256 "$PIN"
diff -r "$RUN/release" "$RUN/pulled" >"$EVIDENCE/cases/pull-diff.txt" 2>&1 && echo identical >>"$EVIDENCE/cases/pull-diff.txt" || true
INIT="$(find "$RUN/pulled/bundles" -type f -size +100M | head -1)"
printf '%s %s\n' "$(stat -f %z "$INIT")" "$(( $(stat -f %b "$INIT") * 512 ))" >"$EVIDENCE/cases/sparse.txt"
echo corrupt >"$RUN/fault"
tool pull-corrupt pull --reference "$REFERENCE" --trust "$RUN/trust.json" --output "$RUN/pulled-corrupt" --pin-leaf-sha256 "$PIN"
rm -f "$RUN/fault"
python3 -c 'import base64,json,os,sys;json.dump({"r01c-test": base64.b64encode(os.urandom(32)).decode()}, open(sys.argv[1], "w"))' "$RUN/other-trust.json"
tool pull-untrusted pull --reference "$REFERENCE" --trust "$RUN/other-trust.json" --output "$RUN/pulled-untrusted" --pin-leaf-sha256 "$PIN"
tool pull-unreachable pull --reference "127.0.0.1:9/koala/runtime@${REFERENCE#*@}" --trust "$RUN/trust.json" --output "$RUN/pulled-down"
# Interrupted: slow blobs, stop the pull once its first file is complete, resume.
echo slow >"$RUN/fault"
"$TOOL" pull --reference "$REFERENCE" --trust "$RUN/trust.json" --output "$RUN/pulled-resume" --pin-leaf-sha256 "$PIN" \
  >/dev/null 2>"$EVIDENCE/cases/pull-interrupted.err" &
PULL_PID=$!
for _ in $(seq 600); do
  [[ "$(find "$RUN/pulled-resume/bundles" -type f ! -name '.*' 2>/dev/null | wc -l)" -ge 1 ]] && break; sleep 0.1
done
kill "$PULL_PID" 2>/dev/null || true; wait "$PULL_PID" 2>/dev/null || true; PULL_PID=""
rm -f "$RUN/fault"
tool pull-resume pull --reference "$REFERENCE" --trust "$RUN/trust.json" --output "$RUN/pulled-resume" --pin-leaf-sha256 "$PIN"

# 5. Import the pulled release and run a lean VM; a full VM is refused.
mkdir -p "$RUN/roots"
tool import import --release "$RUN/pulled" --trust "$RUN/trust.json" --artifact-root "$RUN/roots/artifacts" --state-root "$RUN/roots/state"
SOCK="$RUN/sock/manager.sock"
python3 - "$EVIDENCE/cases/import.out" "$RUN" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor" "$PIN" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$RUN/manager.json" <<'PY'
import json, sys
imported, run, sock, extractor, pin, helper, out = sys.argv[1:8]
config = {"schemaVersion": 1, "stateRoot": f"{run}/roots/state", "storageRoot": f"{run}/roots/storage",
          "runtimeRoot": f"{run}/rt", "artifactRoot": f"{run}/roots/artifacts", "scratchRoot": f"{run}/roots/scratch",
          "socket": sock, "workerCodeIdentifier": "dev.koala.manager", "imageExtractor": extractor,
          "registryLeafSHA256": pin, "networkHelper": helper}
config.update(json.load(open(imported))["configuration"])
json.dump(config, open(out, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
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
kcase() {
  local name="$1"; shift
  set +e; "$KOALA" --socket "$SOCK" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
kcase system-start system start --timeout 120
for _ in $(seq 300); do [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 1 ]] && break; sleep 1; done
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"lean","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},"network":{"internet":false}}}' \
  "$REGISTRY" >"$RUN/lean.json"
kcase lean-create create -f "$RUN/lean.json" --wait --timeout 300
kcase lean-start start lean --wait --timeout 300
kcase lean-exec exec lean -- /bin/sh -c 'cat /proc/version; echo lean-ok'
kcase lean-inspect inspect --json lean
kcase full-refused create dev --catalog ubuntu-24.04 --wait --timeout 120
kcase lean-stop stop lean --wait --timeout 300
kcase lean-rm rm lean --wait --timeout 120
kcase list-final list --json
kcase system-stop system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true

# 6. The canary: in no process argument, evidence file or pulled release.
python3 - "$CANARY" "$RUN/ps.txt" "$EVIDENCE" "$RUN/pulled" "$EVIDENCE/canary-scan.json" <<'PY'
import json, os, sys
canary, ps, *roots, out = sys.argv[1:]
needle = canary.encode(); hits = []; scanned = 0
if needle in open(ps, "rb").read(): hits.append("ps-arguments")
for root in roots:
    for directory, _, names in os.walk(root):
        for name in names:
            scanned += 1
            if needle in open(os.path.join(directory, name), "rb").read(): hits.append(os.path.join(directory, name))
json.dump({"psSamples": open(ps).read().count("\n"), "scannedFiles": scanned, "hits": hits}, open(out, "w"), indent=2)
PY
python3 "$SCRIPT_DIR/validate_r01c.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_R01C_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
