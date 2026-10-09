#!/bin/bash
# B01A2b: put a built koala-broker into KoalaBroker.app, the App Sandbox bundle
# the manager requires (outbound network only; no files outside its container),
# and sign it as packaging does. BINARY is moved into the bundle; an existing
# APP is replaced.
#   koala-broker-app.sh BINARY APP [--unsigned]   (--unsigned: the caller signs)
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BINARY="$1"; APP="$2"
[[ -f "$BINARY" ]] || { echo "no broker binary: $BINARY" >&2; exit 1; }
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mv "$BINARY" "$APP/Contents/MacOS/koala-broker"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-broker</string>
<key>CFBundleIdentifier</key><string>dev.koala.broker</string><key>CFBundleName</key>
<string>KoalaBroker</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
if [[ "${3:-}" != "--unsigned" ]]; then
  codesign --force --sign - --timestamp=none --identifier dev.koala.broker \
    --entitlements "$ROOT/Configuration/koala-broker.entitlements" "$APP" 2>/dev/null
  codesign --verify --strict "$APP"
fi
