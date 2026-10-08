#!/bin/bash
# C06A: put a built koala-net into KoalaNet.app, the App Sandbox bundle the
# network provider requires (a bare executable can't be App Sandboxed), and
# sign it as packaging does. BINARY is moved into the bundle; an existing APP
# is replaced.
#   koala-net-app.sh BINARY APP [--unsigned]   (--unsigned: the caller signs)
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BINARY="$1"; APP="$2"
[[ -f "$BINARY" ]] || { echo "no helper binary: $BINARY" >&2; exit 1; }
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mv "$BINARY" "$APP/Contents/MacOS/koala-net"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-net</string>
<key>CFBundleIdentifier</key><string>dev.koala.network-helper</string><key>CFBundleName</key>
<string>KoalaNet</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
if [[ "${3:-}" != "--unsigned" ]]; then
  codesign --force --sign - --timestamp=none --identifier dev.koala.network-helper \
    --entitlements "$ROOT/Configuration/koala-net.entitlements" "$APP" 2>/dev/null
  codesign --verify --strict "$APP"
fi
