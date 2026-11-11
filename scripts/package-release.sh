#!/bin/bash
# R02B: build, sign and archive a Koala release, and render its Homebrew
# formula and notes. Publishes nothing.
#   package-release.sh --version V --runtime-reference REG/REPO@sha256:D --trust FILE \
#     --release-repo OWNER/REPO --tap OWNER/NAME --output DIR [--build DIR]
# Output: DIR/koala-V-darwin-arm64.tar.gz (+ .sha256), DIR/koala.rb, DIR/RELEASE_NOTES.md
set -euo pipefail
umask 022
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
VERSION=""; REFERENCE=""; TRUST=""; RELEASE_REPO=""; TAP=""; OUTPUT=""; BUILD="$ROOT/.artifacts/release/build"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2" ;; --runtime-reference) REFERENCE="$2" ;; --trust) TRUST="$2" ;;
    --release-repo) RELEASE_REPO="$2" ;; --tap) TAP="$2" ;; --output) OUTPUT="$2" ;; --build) BUILD="$2" ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift 2
done
for value in VERSION REFERENCE TRUST RELEASE_REPO TAP OUTPUT; do
  [[ -n "${!value}" ]] || { echo "missing --$(tr '[:upper:]_' '[:lower:]-' <<<"$value")" >&2; exit 2; }
done
[[ "$RELEASE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$TAP" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
  || { echo "--release-repo and --tap take OWNER/NAME" >&2; exit 2; }
[[ ! -e "$OUTPUT" ]] || { echo "refusing: $OUTPUT exists" >&2; exit 1; }
mkdir -p "$OUTPUT"; OUTPUT="$(CDPATH= cd -- "$OUTPUT" && pwd)"   # absolute: `go -C` changes directory
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/release/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/release/swiftpm-module-cache"
GOMODCACHE_DIR="$ROOT/.artifacts/portable/go-mod"

# 1. Build (the pinned toolchain; config/toolchains.json).
swift --version 2>&1 | head -1
for product in koala koala-transfer koala-manager koala-image-extractor koala-broker; do
  # MAC14 (#445): SwiftPM 6.4's default build system (swiftbuild) can't link
  # koala here, and links modules a product never uses (SwiftNIO and more into
  # koala-broker: 1.2 MB became 10.8 MB). The native build system doesn't.
  swift build --build-system native --disable-sandbox --disable-automatic-resolution \
    --scratch-path "$BUILD" -c release --product "$product" 2>&1 | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"

# 2. The R02A payload layout.
mkdir -p "$OUTPUT"
STAGE="$OUTPUT/stage"; TOP="koala-$VERSION"; PREFIX="$STAGE/$TOP"
mkdir -p "$PREFIX/bin" "$PREFIX/libexec/koala" "$PREFIX/share/koala/entitlements"
cp "$REL/koala" "$REL/koala-transfer" "$PREFIX/bin/"
cp "$REL/koala-manager" "$PREFIX/libexec/koala/"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$GOMODCACHE_DIR" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$OUTPUT/koala-net" ./cmd/koala-net
# C06A: koala-net runs in the App Sandbox, which needs a bundle.
bash "$SCRIPT_DIR/koala-net-app.sh" "$OUTPUT/koala-net" "$PREFIX/libexec/koala/KoalaNet.app" --unsigned
# B01A2b: koala-broker runs in the App Sandbox too (outbound network only).
cp "$REL/koala-broker" "$OUTPUT/koala-broker"
bash "$SCRIPT_DIR/koala-broker-app.sh" "$OUTPUT/koala-broker" "$PREFIX/libexec/koala/KoalaBroker.app" --unsigned
mkdir -p "$PREFIX/share/koala/broker-templates"
cp "$ROOT/Configuration/broker-templates/"*.json "$ROOT/Configuration/broker-templates/README.md" \
  "$PREFIX/share/koala/broker-templates/"
# W14, D10: the agent VM templates (compiled into koala; packaged for
# reading), from each example that has one.
mkdir -p "$PREFIX/share/koala/vm-templates"
for template in "$ROOT"/examples/*/template.json; do
  cp "$template" "$PREFIX/share/koala/vm-templates/$(basename "$(dirname "$template")").json"
done
APP="$PREFIX/libexec/koala/KoalaImageExtractor.app"
mkdir -p "$APP/Contents/MacOS"
cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
cp "$ROOT/config/koala-worker.entitlements" "$ROOT/Configuration/koala-image-extractor.entitlements" \
  "$ROOT/Configuration/koala-net.entitlements" "$ROOT/Configuration/koala-broker.entitlements" \
  "$PREFIX/share/koala/entitlements/"
cp "$ROOT/LICENSE" "$PREFIX/LICENSE"
python3 "$SCRIPT_DIR/release_payload.py" notice "$ROOT" "$BUILD/checkouts" "$GOMODCACHE_DIR" "$PREFIX/NOTICE"

sign() {  # IDENTIFIER PATH [ENTITLEMENTS]
  local output
  output="$(codesign --force --sign - --timestamp=none --identifier "$1" ${3:+--entitlements "$3"} "$2" 2>&1)" \
    || { echo "signing $2 failed: $output" >&2; exit 1; }
  codesign --verify --strict "$2"
}
sign dev.koala.cli "$PREFIX/bin/koala"
sign dev.koala.transfer "$PREFIX/bin/koala-transfer"
sign dev.koala.manager "$PREFIX/libexec/koala/koala-manager" "$ROOT/config/koala-worker.entitlements"
sign dev.koala.network-helper "$PREFIX/libexec/koala/KoalaNet.app" "$ROOT/Configuration/koala-net.entitlements"
sign dev.koala.image-extractor "$APP" "$ROOT/Configuration/koala-image-extractor.entitlements"
sign dev.koala.broker "$PREFIX/libexec/koala/KoalaBroker.app" "$ROOT/Configuration/koala-broker.entitlements"
chmod -R u+rwX,go+rX,go-w "$PREFIX"
# R02K: nothing may load a resource bundle; it would exist only on this Mac.
python3 "$SCRIPT_DIR/release_payload.py" self-contained "$PREFIX"
# S04A1, S04A2B1: crash-test switches exist only in test builds; every
# shipped binary is checked.
bash "$SCRIPT_DIR/check-fault-free.sh" "$PREFIX/bin/koala" "$PREFIX/bin/koala-transfer" \
  "$PREFIX/libexec/koala/koala-manager" "$PREFIX/libexec/koala/KoalaNet.app/Contents/MacOS/koala-net" \
  "$PREFIX/libexec/koala/KoalaBroker.app/Contents/MacOS/koala-broker" "$APP/Contents/MacOS/koala-image-extractor" \
  || { echo "refusing: a shipped binary was built with crash-test switches" >&2; exit 1; }
# MAC14: the sandboxed broker links only what it uses; SwiftNIO in it means the
# build linked unused modules (see the build step above).
# nm runs on its own, so a failure stops the script; grep reads all of it (no
# grep -q: under pipefail, nm's SIGPIPE would turn a match into a pass).
BROKER="$PREFIX/libexec/koala/KoalaBroker.app/Contents/MacOS/koala-broker"
BROKER_SYMBOLS="$(nm -j "$BROKER")"
if [[ "$(grep -c 'NIOCore' <<<"$BROKER_SYMBOLS" || true)" != 0 ]]; then
  echo "FAIL koala-broker: links SwiftNIO, which it doesn't use ($(stat -f %z "$BROKER") bytes)" >&2
  echo "refusing: the broker was built with unused modules" >&2; exit 1
fi
echo "PASS koala-broker: no unused SwiftNIO ($(stat -f %z "$BROKER") bytes)"

# 3. install.json, then the archive and its checksum.
python3 "$SCRIPT_DIR/release_payload.py" install-json "$PREFIX" "$VERSION" "$REFERENCE" "$TRUST"
ARCHIVE="$OUTPUT/koala-$VERSION-darwin-arm64.tar.gz"
SHA="$(python3 "$SCRIPT_DIR/release_payload.py" archive "$STAGE" "$TOP" "$ARCHIVE")"

# 4. The formula and the notes.
KEY_ID="$(python3 -c 'import json,sys;print(next(iter(json.load(open(sys.argv[1])))))' "$TRUST")"
FINGERPRINT="$(python3 -c 'import base64,hashlib,json,sys;print(hashlib.sha256(base64.b64decode(next(iter(json.load(open(sys.argv[1])).values())))).hexdigest())' "$TRUST")"
# The formula's homepage is the release repository's GitHub Pages site
# (homebrew-koala publishes the user guide there). Pages hostnames are lower case.
DOCS_URL="https://$(printf %s "${RELEASE_REPO%%/*}" | tr '[:upper:]' '[:lower:]').github.io/${RELEASE_REPO#*/}/"
python3 "$SCRIPT_DIR/release_payload.py" render "$ROOT/packaging/homebrew/koala.rb.in" "$OUTPUT/koala.rb" \
  "VERSION=$VERSION" "SHA256=$SHA" "RELEASE_REPO=$RELEASE_REPO" "DOCS_URL=$DOCS_URL"
# What changed in this version, from packaging/changes/V.md when it exists.
CHANGES=""
[[ -f "$ROOT/packaging/changes/$VERSION.md" ]] && CHANGES=$'\n'"$(cat "$ROOT/packaging/changes/$VERSION.md")"$'\n'
python3 "$SCRIPT_DIR/release_payload.py" render "$ROOT/packaging/release-notes.md.in" "$OUTPUT/RELEASE_NOTES.md" \
  "CHANGES=$CHANGES" "VERSION=$VERSION" "SHA256=$SHA" "TAP=$TAP" "RUNTIME_REFERENCE=$REFERENCE" "KEY_ID=$KEY_ID" "KEY_FINGERPRINT=$FINGERPRINT"
printf '%s\n' "$ARCHIVE"
