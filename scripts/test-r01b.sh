#!/bin/bash
# R01B: build a signed release from an R01A runtime build with a test key (a
# temporary file keychain; the login keychain is never touched), verify it,
# reject tampered copies, import it into a fresh manager installation and run
# a lean OCI VM and a full `catalog ubuntu-24.04` VM on the launchd manager.
#   KOALA_R01B_RUNTIME_BUILD  the R01A output (default: the newest passing one)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r01b/evidence/$STAMP"
BUILD="${KOALA_R01B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-r01b-${TOKEN:0:8}"
RUNTIME_BUILD="${KOALA_R01B_RUNTIME_BUILD:-$(grep -l "R01A validation passed" "$ROOT"/.artifacts/runtime/*/validator.txt | xargs ls -dt | head -1 | xargs dirname)}"
mkdir -p "$EVIDENCE/cases" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/r01b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/r01b/swiftpm-module-cache"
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

tool() {  # NAME ARGS...: records out/err/exit
  local name="$1"; shift
  set +e; "$TOOL" "$@" >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}

# 1. A test key in a temporary keychain, the release and its verification.
KEYCHAIN_PASSWORD="$(uuidgen)"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN" && security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
tool key-create key create --key-id r01b-test --keychain "$KEYCHAIN"
cp "$EVIDENCE/cases/key-create.out" "$RUN/trust.json"
tool key-create-again key create --key-id r01b-test --keychain "$KEYCHAIN"
tool bundle bundle --runtime-build "$RUNTIME_BUILD" --version "0.1.0-r01b.${TOKEN:0:8}" --key-id r01b-test \
  --keychain "$KEYCHAIN" --output "$RUN/release" --repo "$ROOT"
tool verify verify --release "$RUN/release" --trust "$RUN/trust.json"
cp "$RUN/release/release.json" "$EVIDENCE/release.json"
cp "$RUN/release/licenses/full.json" "$EVIDENCE/licenses-full.json"
cp "$RUN/trust.json" "$EVIDENCE/trust.json"
LEAN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["runtimes"]["lean"]["digest"])' "$RUN/release/release.json")"
FULL="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["runtimes"]["full"]["digest"])' "$RUN/release/release.json")"
CATALOG="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["catalogs"]["ubuntu-24.04"])' "$RUN/release/release.json")"

# 2. Tampered copies (APFS clones) must fail verification.
tamper() {  # NAME PYTHON-MUTATION(path)
  local copy="$RUN/tamper-$1"
  cp -cR "$RUN/release" "$copy"
  python3 - "$copy" "$LEAN" "$FULL" "$CATALOG" <<PY
import os, sys, json
root, lean, full, catalog = sys.argv[1:5]
$2
PY
  tool "tamper-$1" verify --release "$copy" --trust "$RUN/trust.json"
  rm -rf "$copy"
}
tamper blob-byte 'b = os.path.join(root, "bundles/sha256", lean[7:], "blobs/sha256"); f = os.path.join(b, sorted(os.listdir(b))[0]); d = bytearray(open(f, "rb").read()); d[100] ^= 1; os.remove(f); open(f, "wb").write(bytes(d)); os.chmod(f, 0o600)'
tamper manifest 'f = os.path.join(root, "bundles/sha256", full[7:], "manifest.json"); t = open(f).read().replace("\"shutdown\"", "\"reboot\""); os.remove(f); open(f, "w").write(t); os.chmod(f, 0o600)'
tamper catalog 'f = os.path.join(root, "catalogs/sha256", catalog[7:], "manifest.json"); t = open(f).read().replace("\"vcpus\":2", "\"vcpus\":8"); os.remove(f); open(f, "w").write(t); os.chmod(f, 0o600)'
tamper index 'f = os.path.join(root, "release.json"); t = open(f).read().replace("0.1.0-r01b", "0.1.9-r01b"); os.remove(f); open(f, "w").write(t); os.chmod(f, 0o600)'
tamper extra-file 'open(os.path.join(root, "licenses", "extra.json"), "w").write("{}")'
python3 -c 'import base64,json,os,sys;json.dump({"r01b-test": base64.b64encode(os.urandom(32)).decode()}, open(sys.argv[1], "w"))' "$RUN/other-trust.json"
tool tamper-untrusted verify --release "$RUN/release" --trust "$RUN/other-trust.json"

# 3. Import into a fresh installation and boot both runtimes.
mkdir -p "$RUN/roots"
tool import import --release "$RUN/release" --trust "$RUN/trust.json" \
  --artifact-root "$RUN/roots/artifacts" --state-root "$RUN/roots/state"
tool import-again import --release "$RUN/release" --trust "$RUN/trust.json" \
  --artifact-root "$RUN/roots/artifacts" --state-root "$RUN/roots/state"
SOCK="$RUN/sock/manager.sock"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$RUNTIME_BUILD/guest-tools/busybox" --ready "$RUN/registry.json" \
  --audit "$RUN/registry-audit.jsonl" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$EVIDENCE/cases/import.out" "$RUN" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" "$RUN/manager.json" <<'PY'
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

kcase() {  # NAME ARGS...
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

kcase full-create create dev --catalog ubuntu-24.04 --wait --timeout 300
kcase full-start start dev --wait --timeout 300
kcase full-systemd exec dev -- /bin/sh -c 'systemctl is-system-running --wait || true'
kcase full-docker exec dev -- docker info --format '{{.ServerVersion}}'
kcase full-version exec dev -- /bin/sh -c 'cat /proc/version'
kcase full-machine-id exec dev -- /bin/sh -c 'readlink /var/lib/dbus/machine-id; cat /etc/machine-id'
kcase full-inspect inspect --json dev

kcase full-stop stop dev --wait --timeout 300
kcase full-rm rm dev --wait --timeout 120
kcase lean-stop stop lean --wait --timeout 300
kcase lean-rm rm lean --wait --timeout 120
# The manager's own store refuses a corrupted installed runtime: flip one
# byte of the imported lean kernel (a copy; the release is unaffected).
python3 - "$RUN/roots/artifacts/bundles/sha256/${LEAN#sha256:}" <<'PY'
import json, os, sys
bundle = sys.argv[1]
kernel = next(a["sha256"] for a in json.load(open(os.path.join(bundle, "manifest.json")))["artifacts"] if a["role"] == "kernel")
path = os.path.join(bundle, "blobs", "sha256", kernel)
data = bytearray(open(path, "rb").read()); data[4096] ^= 1
os.remove(path); open(path, "wb").write(bytes(data)); os.chmod(path, 0o600)
PY
sed 's/"name":"lean"/"name":"lean2"/' "$RUN/lean.json" >"$RUN/lean2.json"
kcase corrupt-create create -f "$RUN/lean2.json" --wait --timeout 300
kcase corrupt-start start lean2 --wait --timeout 300
kcase corrupt-rm rm lean2 --wait --timeout 120
kcase list-final list --json
kcase system-stop system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true

# 4. Nothing secret in the release: the keychain password, private-key
#    markers and the keychain itself are absent; the file set is the index's.
python3 - "$RUN/release" "$KEYCHAIN_PASSWORD" "$EVIDENCE/release-scan.json" <<'PY'
import json, os, re, sys
root, password, out = sys.argv[1:4]
# The release key's bytes are scanned for in the unit tests (the key is only
# readable by koala-runtime). Generic PEM patterns are not used: libgnutls
# carries public self-test keys (see R01B Review).
patterns = {"keychain-password": re.compile(re.escape(password.encode())),
            "keychain-file": re.compile(rb"^kych", re.M)}
hits, files = [], []
for directory, _, names in os.walk(root):
    for name in names:
        path = os.path.join(directory, name); relative = os.path.relpath(path, root); files.append(relative)
        data = open(path, "rb").read()
        hits += [{"file": relative, "needle": label} for label, pattern in patterns.items() if pattern.search(data)]
json.dump({"files": sorted(files), "hits": hits}, open(out, "w"), indent=2)
PY
python3 "$SCRIPT_DIR/validate_r01b.py" "$EVIDENCE" "$RUNTIME_BUILD" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_R01B_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
