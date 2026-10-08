#!/bin/bash
# R02A: `koala system install|uninstall` on this host with the real LaunchAgent
# label (refused if one exists) and `--root` under the run directory.
# Payloads A and B (this tree, two versions), C (a manager that exits at
# startup) and D (a damaged copy of A); a lean runtime published with a
# throwaway key to the pinned registry fixture. Cases: install, repeat,
# upgrade refused with a running VM then drained, data kept, rollback from a
# manager that won't start, a damaged payload, a newer state schema, uninstall
# keeping data, reinstall, purge.
#   KOALA_R02A_RUNTIME_BUILD  the R01A output (default: the newest passing one)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02a/evidence/$STAMP"
BUILD="${KOALA_R02A_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-r02a-${TOKEN:0:8}"
RUNTIME_BUILD="${KOALA_R02A_RUNTIME_BUILD:-$(grep -l "R01A validation passed" "$ROOT"/.artifacts/runtime/*/validator.txt | xargs ls -dt | head -1 | xargs dirname)}"
INSTALL_ROOT="$RUN/root"
RT="$HOME/.koala/run"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
if [[ -e "$RT" ]]; then echo "refusing: $RT exists (another installation's runtime root)" >&2; exit 1; fi
mkdir -p "$EVIDENCE/cases" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/r02a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/r02a/swiftpm-module-cache"
KEYCHAIN="$RUN/release-test.keychain-db"
REGISTRY_PID=""
keychain_items() { security dump-keychain 2>/dev/null | grep -cE '"svce"<blob>="dev\.koala\.(registry|guest-secret)\.v1"' || true; }
cleanup() {
  launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RT/" >/dev/null 2>&1 || true
  security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$RUN" "$RT"; rmdir "$HOME/.koala" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
keychain_items >"$EVIDENCE/keychain-before.txt"

for product in koala koala-transfer koala-manager koala-image-extractor koala-runtime; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
mkdir -p "$RUN/bin"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/bin/koala-net" ./cmd/koala-net
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/bin/koala-net" "$RUN/KoalaNet.app"   # C06A
TOOL="$RUN/bin/koala-runtime"; cp "$REL/koala-runtime" "$TOOL"
codesign --force --sign - --identifier dev.koala.runtime-tool "$TOOL"

# A lean runtime, published to the pinned fixture with a throwaway key.
security create-keychain -p "$TOKEN" "$KEYCHAIN" && security unlock-keychain -p "$TOKEN" "$KEYCHAIN"
"$TOOL" key create --key-id r02a-test --keychain "$KEYCHAIN" >"$RUN/trust.json"
"$TOOL" bundle --runtime-build "$RUNTIME_BUILD" --version "0.1.0-r02a" --key-id r02a-test --keychain "$KEYCHAIN" \
  --output "$RUN/release" --repo "$ROOT" --profiles lean >"$EVIDENCE/bundle.json"
PASSWORD="r02a-$(uuidgen)"; printf '%s' "$PASSWORD" >"$RUN/password"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" --key "$RUN/key.pem" \
  --busybox "$RUNTIME_BUILD/guest-tools/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  --password-file "$RUN/password" --fault-file "$RUN/fault" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
"$TOOL" publish --release "$RUN/release" --trust "$RUN/trust.json" --repository "$REGISTRY/koala/runtime" \
  --tag "0.1.0-r02a" --username developer --password-stdin --pin-leaf-sha256 "$PIN" <"$RUN/password" >"$EVIDENCE/publish.json"
REFERENCE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["reference"])' "$EVIDENCE/publish.json")"

# Payloads: the R02A layout with install.json (R02B will produce the real one).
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
payload() {  # DIR VERSION MANAGER-BINARY
  local dir="$1"
  mkdir -p "$dir/bin" "$dir/libexec/koala" "$dir/share/koala/entitlements"
  cp "$REL/koala" "$REL/koala-transfer" "$dir/bin/"
  cp "$3" "$dir/libexec/koala/koala-manager"; cp -R "$RUN/KoalaNet.app" "$dir/libexec/koala/"
  cp -R "$APP" "$dir/libexec/koala/"
  cp "$ROOT/config/koala-worker.entitlements" "$dir/share/koala/entitlements/"
  cp "$ROOT/Configuration/koala-image-extractor.entitlements" "$ROOT/Configuration/koala-net.entitlements" \
    "$dir/share/koala/entitlements/"
  printf 'test payload\n' >"$dir/LICENSE"
  python3 - "$dir" "$2" "$REFERENCE" "$RUN/trust.json" <<'PY'
import hashlib, json, os, sys
prefix, version, reference, trust = sys.argv[1:5]
files = {}
for base, _, names in os.walk(prefix):
    for name in names:
        path = os.path.join(base, name); relative = os.path.relpath(path, prefix)
        if relative != "share/koala/install.json":
            files[relative] = hashlib.sha256(open(path, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": version, "files": files, "runtime": {"reference": reference},
           "trust": json.load(open(trust))}, open(os.path.join(prefix, "share/koala/install.json"), "w"), sort_keys=True)
PY
}
PA="$RUN/payload-a"; PB="$RUN/payload-b"; PC="$RUN/payload-c"; PD="$RUN/payload-d"
payload "$PA" 0.0.1-r02a "$REL/koala-manager"
payload "$PB" 0.0.2-r02a "$REL/koala-manager"
payload "$PC" 0.0.3-r02a "$REL/koala-transfer"     # exits at once with --config: a manager that won't start
cp -R "$PA" "$PD"; printf 'damaged' >>"$PD/libexec/koala/KoalaNet.app/Contents/MacOS/koala-net"

kcase() {  # NAME PAYLOAD ARGS...
  local name="$1" prefix="$2"; shift 2
  set +e; "$prefix/bin/koala" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
snapshot() {  # NAME: the plist's manager path, job presence, installed versions
  { plutil -extract ProgramArguments.0 raw "$PLIST" 2>/dev/null || echo "no-plist"
    launchctl print "$JOB" >/dev/null 2>&1 && echo "job-loaded" || echo "job-absent"
    { ls "$INSTALL_ROOT/versions" 2>/dev/null || true; } | tr '\n' ' '; echo; } >"$EVIDENCE/cases/$1.state"
}
INSTALL=(system install --root "$INSTALL_ROOT" --registry-leaf-sha256 "$PIN")
IMAGE="$REGISTRY/tools/busybox:v1"

# 1. Install A, inspect it, run a job, and leave a persistent VM with data running.
kcase version-a "$PA" --version
kcase install-a "$PA" --json "${INSTALL[@]}"
snapshot install-a
cp "$PLIST" "$EVIDENCE/installed.plist"; cp "$INSTALL_ROOT/manager.json" "$EVIDENCE/manager.json"
for item in koala-manager KoalaNet.app KoalaImageExtractor.app; do
  path="$INSTALL_ROOT/versions/0.0.1-r02a/$item"
  { codesign --verify --strict "$path" 2>&1 && echo "verify-ok"; codesign -dv "$path" 2>&1 | grep -E '^Identifier='
    codesign --display --entitlements - --xml "$path" 2>/dev/null; echo; } >"$EVIDENCE/cases/sign-$item.txt"
done
stat -f '%Sp %Su %N' "$INSTALL_ROOT" "$INSTALL_ROOT/manager.json" "$PLIST" "$INSTALL_ROOT/versions/0.0.1-r02a/koala-manager" \
  >"$EVIDENCE/cases/modes.txt"
ps -axo user,args | grep -F "$INSTALL_ROOT/versions/" | grep -v grep >"$EVIDENCE/cases/manager-process.txt" || true
kcase run-a "$PA" run --image "$IMAGE" -- /bin/sh -c 'echo r02a-run-ok'
kcase volume "$PA" volume create data --size 128MiB --wait --timeout 120
kcase create "$PA" create dev --image "$IMAGE" --mode environment --cpus 1 --memory 512 --disk 1024 --volume data:/data --wait --timeout 300
kcase start-a "$PA" start dev --wait --timeout 300
kcase write "$PA" exec dev -- /bin/sh -c "echo r02a-data-$TOKEN >/data/file && sync && cat /data/file"
kcase install-a-again "$PA" --json "${INSTALL[@]}"

# 2. Upgrade to B: refused with a running VM, then drained with --stop-vms.
kcase install-b-refused "$PB" "${INSTALL[@]}"
snapshot install-b-refused
kcase info-after-refused "$PA" --json system info
kcase install-b "$PB" --json "${INSTALL[@]}" --stop-vms
snapshot install-b
kcase version-b "$PB" --version
kcase start-b "$PB" start dev --wait --timeout 300
kcase read-b "$PB" exec dev -- /bin/busybox cat /data/file

# 3. C's manager exits at startup: the install rolls back to B.
kcase install-c "$PC" "${INSTALL[@]}" --stop-vms
snapshot install-c
kcase info-after-c "$PB" --json system info

# 4. A damaged payload is refused before any change.
kcase install-d "$PD" "${INSTALL[@]}" --stop-vms
snapshot install-d

# 5. A state database newer than any installed manager supports: refused, unchanged.
kcase stop-for-schema "$PB" system stop --stop-vms --timeout 300
DB="$INSTALL_ROOT/state/state.sqlite3"
sqlite3 "$DB" 'PRAGMA user_version;' >"$EVIDENCE/cases/schema-before.txt"
sqlite3 "$DB" 'PRAGMA user_version = 999;'
kcase install-a-newer-schema "$PA" "${INSTALL[@]}" --stop-vms
snapshot install-a-newer-schema
tail -5 "$INSTALL_ROOT/logs/manager.log" >"$EVIDENCE/cases/manager-log-newer-schema.txt" 2>&1 || true
sqlite3 "$DB" "PRAGMA user_version = $(cat "$EVIDENCE/cases/schema-before.txt");"
kcase start-after-schema "$PB" system start --timeout 120

# 6. Uninstall: refused with a running VM, then drained; data kept; reinstall sees it.
kcase start-dev-again "$PB" start dev --wait --timeout 300
kcase uninstall-refused "$PB" system uninstall --root "$INSTALL_ROOT"
snapshot uninstall-refused
kcase uninstall "$PB" --json system uninstall --root "$INSTALL_ROOT" --stop-vms
snapshot uninstall
ls -la "$INSTALL_ROOT" >"$EVIDENCE/cases/after-uninstall-ls.txt" 2>&1 || true
[[ -e "$RT" ]] && echo present >"$EVIDENCE/cases/rt-after-uninstall.txt" || echo absent >"$EVIDENCE/cases/rt-after-uninstall.txt"
kcase reinstall "$PB" --json "${INSTALL[@]}"
kcase list-reinstalled "$PB" list --json
kcase start-reinstalled "$PB" start dev --wait --timeout 300
kcase read-reinstalled "$PB" exec dev -- /bin/busybox cat /data/file

# 7. Purge: refused without --yes, then everything under the root is gone.
kcase purge-refused "$PB" system uninstall --root "$INSTALL_ROOT" --purge --stop-vms
[[ -d "$INSTALL_ROOT" ]] && echo present >"$EVIDENCE/cases/root-after-purge-refused.txt" || echo absent >"$EVIDENCE/cases/root-after-purge-refused.txt"
kcase purge "$PB" --json system uninstall --root "$INSTALL_ROOT" --purge --yes --stop-vms
snapshot purge
[[ -e "$INSTALL_ROOT" ]] && echo present >"$EVIDENCE/cases/root-after-purge.txt" || echo absent >"$EVIDENCE/cases/root-after-purge.txt"
pgrep -f -- "--run-dir $RT/" >"$EVIDENCE/workers-final.txt" || true
keychain_items >"$EVIDENCE/keychain-after.txt"
printf '%s\n' "$TOKEN" >"$EVIDENCE/token.txt"

python3 "$SCRIPT_DIR/validate_r02a.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_R02A_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
