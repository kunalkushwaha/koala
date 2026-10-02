#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUTPUT_ROOT="${KOALA_F09_OUT:-$ROOT/.artifacts/f09}"
PACKAGE="$ROOT/Experiments/F09"
BIN="$OUTPUT_ROOT/bin"
HELPERS="$OUTPUT_ROOT/helpers"
rm -rf "$BIN" "$HELPERS" "$OUTPUT_ROOT/signing"
mkdir -p "$BIN" "$HELPERS" "$OUTPUT_ROOT/build" "$OUTPUT_ROOT/clang-module-cache" \
  "$OUTPUT_ROOT/signing" "$ROOT/.artifacts/portable/go-cache" "$ROOT/.artifacts/portable/go-mod"

COMMON=(
  --package-path "$PACKAGE"
  --scratch-path "$OUTPUT_ROOT/build"
  --cache-path "$ROOT/.artifacts/f02/cache"
  --config-path "$ROOT/.artifacts/f02/config"
  --security-path "$ROOT/.artifacts/f02/security"
  --disable-sandbox
  --configuration release
)
CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" xcrun swift build "${COMMON[@]}" \
  --product koala-f09 >&2
SWIFT_BIN="$(CLANG_MODULE_CACHE_PATH="$OUTPUT_ROOT/clang-module-cache" \
  xcrun swift build "${COMMON[@]}" --show-bin-path)"

cp "$SWIFT_BIN/koala-f09" "$BIN/koala-f09-manager"
codesign --force --sign - --timestamp=none --identifier dev.koala.f09.manager \
  "$BIN/koala-f09-manager" >&2

make_app() {
  local name="$1"
  local identifier="$2"
  local source="$3"
  local entitlements="$4"
  local app="$HELPERS/$name.app"
  local executable="$app/Contents/MacOS/$name"
  mkdir -p "$app/Contents/MacOS"
  cp "$source" "$executable"
  cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$identifier</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
</dict></plist>
EOF
  plutil -lint "$app/Contents/Info.plist" >/dev/null
  codesign --force --sign - --timestamp=none --identifier "$identifier" \
    --entitlements "$entitlements" "$app" >&2
  codesign --verify --deep --strict --verbose=2 "$app" >&2
  codesign -d --entitlements :- "$executable" \
    > "$OUTPUT_ROOT/signing/$name.entitlements.plist" 2>&1
  codesign -dvv "$executable" \
    > "$OUTPUT_ROOT/signing/$name.codesign.txt" 2>&1
}

make_app KoalaF09Worker dev.koala.f09.worker "$SWIFT_BIN/koala-f09" \
  "$PACKAGE/worker.entitlements"
make_app KoalaF09WorkerSeatbelt dev.koala.f09.worker-seatbelt "$SWIFT_BIN/koala-f09" \
  "$PACKAGE/worker-seatbelt.entitlements"
make_app KoalaF09NetworkProbe dev.koala.f09.network "$SWIFT_BIN/koala-f09" \
  "$PACKAGE/network.entitlements"
make_app KoalaF09Image dev.koala.f09.image "$SWIFT_BIN/koala-f09" \
  "$PACKAGE/extractor.entitlements"

GOCACHE="$ROOT/.artifacts/portable/go-cache" \
GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' \
    -o "$OUTPUT_ROOT/koala-net-f09.unsigned" ./cmd/koala-net-f09
make_app KoalaNetF09 dev.koala.f09.network "$OUTPUT_ROOT/koala-net-f09.unsigned" \
  "$PACKAGE/network.entitlements"

codesign --verify --strict --verbose=2 "$BIN/koala-f09-manager" >&2
codesign -d --entitlements :- "$BIN/koala-f09-manager" \
  > "$OUTPUT_ROOT/signing/koala-f09-manager.entitlements.plist" 2>&1
codesign -dvv "$BIN/koala-f09-manager" \
  > "$OUTPUT_ROOT/signing/koala-f09-manager.codesign.txt" 2>&1
find "$BIN" "$HELPERS" -type f -perm -111 -print0 | sort -z | xargs -0 shasum -a 256 \
  > "$OUTPUT_ROOT/binary-sha256.txt"
printf '%s\n' "$OUTPUT_ROOT"
