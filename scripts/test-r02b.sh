#!/bin/bash
# R02B: package a release twice (a throwaway key; a lean runtime published to
# the pinned registry fixture), compare the archives, check the archive,
# formula and notes, then install from the unpacked archive with R02A, run a
# job and purge. Uses the real LaunchAgent label (refused if one exists) and
# `--root` under the run directory. Publishes nothing.
#   KOALA_R02B_RUNTIME_BUILD  the R01A output (default: the newest passing one)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02b/evidence/$STAMP"
BUILD="${KOALA_R02B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-r02b-${TOKEN:0:8}"
RUNTIME_BUILD="${KOALA_R02B_RUNTIME_BUILD:-$(grep -l "R01A validation passed" "$ROOT"/.artifacts/runtime/*/validator.txt | xargs ls -dt | head -1 | xargs dirname)}"
VERSION="0.0.0-test"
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
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/r02b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/r02b/swiftpm-module-cache"
KEYCHAIN="$RUN/release-test.keychain-db"
REGISTRY_PID=""
cleanup() {
  launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RT/" >/dev/null 2>&1 || true
  security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$RUN" "$RT"; rmdir "$HOME/.koala" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-runtime 2>&1 | tail -1
TOOL="$RUN/koala-runtime"; cp "$BUILD/arm64-apple-macosx/release/koala-runtime" "$TOOL"
codesign --force --sign - --identifier dev.koala.runtime-tool "$TOOL"

# A lean runtime, published to the pinned fixture with a throwaway key.
security create-keychain -p "$TOKEN" "$KEYCHAIN" && security unlock-keychain -p "$TOKEN" "$KEYCHAIN"
"$TOOL" key create --key-id r02b-test --keychain "$KEYCHAIN" >"$RUN/trust.json"
cp "$RUN/trust.json" "$EVIDENCE/trust.json"
"$TOOL" bundle --runtime-build "$RUNTIME_BUILD" --version "0.1.0-r02b" --key-id r02b-test --keychain "$KEYCHAIN" \
  --output "$RUN/release" --repo "$ROOT" --profiles lean >"$EVIDENCE/bundle.json"
printf 'r02b-%s' "$(uuidgen)" >"$RUN/password"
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
  --tag "0.1.0-r02b" --username developer --password-stdin --pin-leaf-sha256 "$PIN" <"$RUN/password" >"$EVIDENCE/publish.json"
REFERENCE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["reference"])' "$EVIDENCE/publish.json")"
echo "$REFERENCE" >"$EVIDENCE/reference.txt"

# 1. Package twice.
for n in 1 2; do
  set +e
  bash "$SCRIPT_DIR/package-release.sh" --version "$VERSION" --runtime-reference "$REFERENCE" --trust "$RUN/trust.json" \
    --release-repo example/koala-releases --tap example/koala --output "$RUN/out$n" --build "$BUILD" \
    >"$EVIDENCE/cases/package-$n.out" 2>"$EVIDENCE/cases/package-$n.err"
  echo $? >"$EVIDENCE/cases/package-$n.exit"; set -e
done
ARCHIVE="koala-$VERSION-darwin-arm64.tar.gz"
mkdir -p "$EVIDENCE/release"
cp "$RUN/out1/$ARCHIVE" "$RUN/out1/$ARCHIVE.sha256" "$RUN/out1/koala.rb" "$RUN/out1/RELEASE_NOTES.md" "$EVIDENCE/release/"
cp "$RUN/out2/$ARCHIVE" "$EVIDENCE/release/second-$ARCHIVE"
ruby -c "$RUN/out1/koala.rb" >"$EVIDENCE/cases/ruby-c.out" 2>&1 && echo 0 >"$EVIDENCE/cases/ruby-c.exit" || echo 1 >"$EVIDENCE/cases/ruby-c.exit"

# 2. Unpack as a user would, then check signatures in place.
mkdir -p "$RUN/user"
tar -xzf "$RUN/out1/$ARCHIVE" -C "$RUN/user"
PA="$RUN/user/koala-$VERSION"
for item in bin/koala bin/koala-transfer libexec/koala/koala-manager libexec/koala/KoalaNet.app libexec/koala/KoalaImageExtractor.app; do
  name="$(basename "$item")"
  { codesign --verify --strict "$PA/$item" 2>&1 && echo "verify-ok"; codesign -dv "$PA/$item" 2>&1 | grep -E '^Identifier='
    codesign --display --entitlements - --xml "$PA/$item" 2>/dev/null; echo; } >"$EVIDENCE/cases/sign-$name.txt"
done
find "$PA" -type l >"$EVIDENCE/cases/symlinks.txt"

# 3. Install from the unpacked archive (R02A), run a job, purge.
kcase() {  # NAME ARGS...
  local name="$1"; shift
  set +e; "$PA/bin/koala" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
kcase version --version
kcase install --json system install --root "$INSTALL_ROOT" --registry-leaf-sha256 "$PIN"
kcase run run --image "$REGISTRY/tools/busybox:v1" -- /bin/sh -c 'echo r02b-run-ok'
kcase purge --json system uninstall --root "$INSTALL_ROOT" --purge --yes --stop-vms
[[ -e "$INSTALL_ROOT" || -e "$PLIST" ]] && echo present >"$EVIDENCE/cases/after-purge.txt" || echo absent >"$EVIDENCE/cases/after-purge.txt"
pgrep -f -- "--run-dir $RT/" >"$EVIDENCE/workers-final.txt" || true

python3 "$SCRIPT_DIR/validate_r02b.py" "$EVIDENCE" "$PA" | tee "$EVIDENCE/validator.stdout"
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
