#!/bin/bash
# C06A: koala-net runs in the App Sandbox. Packages this tree and checks the
# shipped KoalaNet.app's signature; runs a provider session with it (the
# kernel's sandbox check must deny the helper each target, which the
# unsandboxed fixture can open) and with the same binary signed bare (which
# must be refused); then runs a probe signed exactly like the helper, which
# must fail to read or create the targets that its unsandboxed control can.
# Targets: sentinel files under a temporary home directory (a user file, a VM
# disk, manager state, a keychain database) and the user's default Koala root
# (checked by sandbox_check and opened read-only by the fixture, never read
# or changed). Residual: the App Sandbox base profile lets every sandboxed
# process use ~/Library/Keychains; the login keychain database is checked
# the same way and read (one byte, never written) by the probe, and the
# result is recorded, not required.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
E="$ROOT/.artifacts/c06a/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
RUN="/tmp/koala-c06a-${TOKEN:0:8}"
HOMEDIR="$HOME/.koala-c06a-${TOKEN:0:8}"
OUT="$ROOT/.artifacts/c06a/package-${TOKEN:0:8}"
VERSION="0.1.0-c06a"
REFERENCE="$(python3 -c "import json;print(json.load(open('.artifacts/release/0.1.0-preview.1/publish.json'))['reference'])")"
echo "evidence: $E"
cleanup() { rm -rf "$RUN" "$HOMEDIR"; }
trap cleanup EXIT

{ sw_vers; swift --version 2>&1; go version; git rev-parse HEAD; git status --short; } >"$E/toolchain.txt" 2>&1

# 1. The package.
bash scripts/package-release.sh --version "$VERSION" --runtime-reference "$REFERENCE" \
  --trust packaging/trust/koala-release-1.json --release-repo kunalkushwaha/homebrew-koala \
  --tap kunalkushwaha/koala --output "$OUT" >"$E/package.txt" 2>&1
mkdir -p "$RUN/payload"
tar -xzf "$OUT/koala-$VERSION-darwin-arm64.tar.gz" -C "$RUN/payload"
PREFIX="$RUN/payload/koala-$VERSION"
APP="$PREFIX/libexec/koala/KoalaNet.app"
HELPER="$APP/Contents/MacOS/koala-net"
{ codesign --verify --strict "$APP" 2>&1 && echo "verify-ok"; codesign -dv "$APP" 2>&1 | grep -E '^(Identifier|Format)='; } \
  >"$E/sign.txt"
codesign --display --entitlements - --xml "$APP" >"$E/entitlements.plist" 2>/dev/null
cp "$APP/Contents/Info.plist" "$E/Info.plist"
cp "$PREFIX/share/koala/install.json" "$E/install.json"
find "$PREFIX/libexec" | sed "s#^$PREFIX/##" | sort >"$E/libexec.txt"
[[ ! -e "$PREFIX/libexec/koala/koala-net" ]] && echo "absent" >"$E/bare-helper-in-payload.txt" || echo "present" >"$E/bare-helper-in-payload.txt"

# 2. The same binary, signed bare (the old packaging).
mkdir -p "$RUN/bare"; cp "$HELPER" "$RUN/bare/koala-net"
codesign --force --sign - --timestamp=none --identifier dev.koala.network-helper "$RUN/bare/koala-net" 2>/dev/null
codesign --display --entitlements - --xml "$RUN/bare/koala-net" >"$E/bare-entitlements.plist" 2>/dev/null || true

# 3. The targets: positive controls first (each exists and is readable).
mkdir -p "$HOMEDIR/vm" "$HOMEDIR/state" "$HOMEDIR/keychain"
chmod 700 "$HOMEDIR"
for f in user.txt vm/disk.img state/manager.json keychain/c06a.keychain-db; do
  head -c 4096 /dev/urandom >"$HOMEDIR/$f"
done
TARGETS=("$HOMEDIR/user.txt" "$HOMEDIR/vm/disk.img" "$HOMEDIR/state/manager.json" "$HOMEDIR/keychain/c06a.keychain-db")
REAL=()
[[ -d "$HOME/Library/Application Support/Koala" ]] && REAL+=("$HOME/Library/Application Support/Koala")
RESIDUAL=()
[[ -f "$HOME/Library/Keychains/login.keychain-db" ]] && RESIDUAL+=("$HOME/Library/Keychains/login.keychain-db")
printf '%s\n' "${TARGETS[@]}" ${REAL[@]+"${REAL[@]}"} >"$E/targets.txt"
printf '%s\n' ${RESIDUAL[@]+"${RESIDUAL[@]}"} >"$E/residual.txt"

# 4. Provider sessions: the bundle, then the bare binary.
swift build --product koala-network-fixture >"$E/fixture-build.txt" 2>&1
FIXTURE="$ROOT/.build/arm64-apple-macosx/debug/koala-network-fixture"
set +e
"$FIXTURE" confinement "$HELPER" "$RUN/bare/koala-net" "$RUN/work" "${TARGETS[@]}" ${REAL[@]+"${REAL[@]}"} ${RESIDUAL[@]+"${RESIDUAL[@]}"} \
  >"$E/confinement.json" 2>"$E/confinement.err"
echo $? >"$E/confinement.exit"
set -e
cp -R "$RUN/work" "$E/work" 2>/dev/null || true

# 5. The probe: unsandboxed control, then signed like the helper.
mkdir -p "$RUN/probe"
clang -Wall -Wextra -Werror -o "$RUN/probe/koala-sandbox-probe" scripts/fixtures/koala-sandbox-probe.c
PROBE_APP="$RUN/probe/KoalaNetProbe.app"; mkdir -p "$PROBE_APP/Contents/MacOS"
cp "$RUN/probe/koala-sandbox-probe" "$PROBE_APP/Contents/MacOS/"
sed 's#<string>koala-net</string>#<string>koala-sandbox-probe</string>#' "$APP/Contents/Info.plist" >"$PROBE_APP/Contents/Info.plist"
codesign --force --sign - --timestamp=none --identifier dev.koala.network-helper \
  --entitlements Configuration/koala-net.entitlements "$PROBE_APP" 2>/dev/null
codesign --display --entitlements - --xml "$PROBE_APP" >"$E/probe-entitlements.plist" 2>/dev/null
PROBE_ARGS=("${TARGETS[@]}" "w:$HOMEDIR" "w:$HOMEDIR/vm" "w:$HOMEDIR/state")
"$RUN/probe/koala-sandbox-probe" "${PROBE_ARGS[@]}" >"$E/probe-control.jsonl"
"$PROBE_APP/Contents/MacOS/koala-sandbox-probe" "${PROBE_ARGS[@]}" >"$E/probe-sandboxed.jsonl"
"$PROBE_APP/Contents/MacOS/koala-sandbox-probe" ${RESIDUAL[@]+"${RESIDUAL[@]}"} >"$E/probe-residual.jsonl"
ls -la "$HOMEDIR" "$HOMEDIR/vm" "$HOMEDIR/state" >"$E/targets-after.txt"

python3 scripts/validate_c06a.py "$E" | tee "$E/validator.txt"
