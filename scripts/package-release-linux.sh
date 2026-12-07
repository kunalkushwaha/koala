#!/bin/bash
# L09C: build and archive a Koala release for Linux (x86_64), and render its
# notes. Publishes nothing. The Linux counterpart of package-release.sh; run
# it in the pinned Swift image (config/toolchains.json), as check-linux.sh:
#   docker run --rm -v "$PWD":/src:ro -v koala-linux-build:/build -v OUT_PARENT:/out \
#     -v VM_TOOLS:/vm-tools:ro swift@sha256:... /src/scripts/package-release-linux.sh \
#     --version V --runtime-reference REG/REPO@sha256:D --vm-tools /vm-tools --output /out/DIR
#   VM_TOOLS holds cloud-hypervisor and virtiofsd (Experiments/L02/.work's
#   bin/ and virtiofsd/ are fine: each is found by name), checked against
#   packaging/linux/vm-tools.json.
# Output: DIR/koala-V-linux-amd64.tar.gz and DIR/koala_V_amd64.deb (each
# with a .sha256), DIR/RELEASE_NOTES.md
set -euo pipefail
umask 022
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
VERSION=""; REFERENCE=""; VM_TOOLS=""; OUTPUT=""; BUILD="/build/release-linux"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2" ;; --runtime-reference) REFERENCE="$2" ;; --vm-tools) VM_TOOLS="$2" ;;
    --output) OUTPUT="$2" ;; --build) BUILD="$2" ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift 2
done
for value in VERSION REFERENCE VM_TOOLS OUTPUT; do
  [[ -n "${!value}" ]] || { echo "missing --$(tr '[:upper:]_' '[:lower:]-' <<<"$value")" >&2; exit 2; }
done
[[ "$(uname -s)/$(uname -m)" == Linux/x86_64 ]] || { echo "package-release-linux.sh builds on x86_64 Linux" >&2; exit 1; }
[[ ! -e "$OUTPUT" ]] || { echo "refusing: $OUTPUT exists" >&2; exit 1; }

# The build's libraries (check-linux.sh's list), and python3 for
# release_payload.py, curl for the pinned Go, when this image lacks them.
PACKAGES=(libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev python3 curl ca-certificates)
missing=()
for package in "${PACKAGES[@]}"; do dpkg -s "$package" >/dev/null 2>&1 || missing+=("$package"); done
if [[ ${#missing[@]} -gt 0 ]]; then
  [[ "$(id -u)" = 0 ]] || { echo "install ${missing[*]}" >&2; exit 1; }
  apt-get update -qq >/dev/null && apt-get install -y -qq "${missing[@]}" >/dev/null
fi
# Fail on a bad version or reference before the build, not after it.
python3 "$SCRIPT_DIR/release_payload.py" check-version "$VERSION" "$REFERENCE"
mkdir -p "$OUTPUT" "$BUILD/tmp"; OUTPUT="$(CDPATH= cd -- "$OUTPUT" && pwd)"
export TMPDIR="$BUILD/tmp"
[[ "$(id -u)" = 0 ]] && git config --global --add safe.directory '*'

# 1. Build: release, with the Swift runtime and Foundation linked in (a clean
# Ubuntu has no Swift libraries).
swift --version 2>&1 | head -1
cd "$ROOT"
for product in koala koala-transfer koala-manager koala-image-extractor koala-broker koala-confine; do
  swift build --disable-automatic-resolution --scratch-path "$BUILD" -c release --static-swift-stdlib \
    --product "$product" 2>&1 | tail -1
done
REL="$BUILD/x86_64-unknown-linux-gnu/release"
# koala-net with the toolchain go.mod names (check-linux.sh's pin), static.
GO_VERSION=1.26.2
GO_SHA256=990e6b4bbba816dc3ee129eaeaf4b42f17c2800b88a2166c265ac1a200262282  # go1.26.2.linux-amd64.tar.gz
GO_ROOT="$BUILD/go-$GO_VERSION"
if [[ ! -x "$GO_ROOT/go/bin/go" ]]; then
  mkdir -p "$GO_ROOT"
  curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" -o "$GO_ROOT/go.tar.gz"
  echo "$GO_SHA256  $GO_ROOT/go.tar.gz" | sha256sum -c --quiet -
  tar -xzf "$GO_ROOT/go.tar.gz" -C "$GO_ROOT" && rm "$GO_ROOT/go.tar.gz"
fi
export PATH="$GO_ROOT/go/bin:$PATH"
GOMODCACHE_DIR="$BUILD/go-mod"
(cd "$ROOT/NetworkHelper" && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE="$BUILD/go-cache" GOMODCACHE="$GOMODCACHE_DIR" \
  go build -trimpath -buildvcs=false -ldflags '-s -w' -o "$OUTPUT/koala-net" ./cmd/koala-net)

# 2. The payload: L06F2's layout, with L07G2's VM programs.
STAGE="$OUTPUT/stage"; TOP="koala-$VERSION"; PREFIX="$STAGE/$TOP"
mkdir -p "$PREFIX/bin" "$PREFIX/libexec/koala"
cp "$REL/koala" "$REL/koala-transfer" "$PREFIX/bin/"
cp "$REL/koala-manager" "$REL/koala-image-extractor" "$REL/koala-broker" "$REL/koala-confine" "$PREFIX/libexec/koala/"
# The Swift binaries without debug information (the manager: 240 MB to
# 145 MB); the symbol table stays, so a crash's backtrace names its
# functions. koala-net is built without either, and the pinned programs
# below are shipped exactly as pinned.
for binary in "$PREFIX/bin/"* "$PREFIX/libexec/koala/"*; do strip --strip-debug "$binary"; done
mv "$OUTPUT/koala-net" "$PREFIX/libexec/koala/"
for tool in cloud-hypervisor virtiofsd; do
  found="$(find "$VM_TOOLS" -maxdepth 2 -type f -name "$tool" | head -1)"
  [[ -n "$found" ]] || { echo "refusing: no $tool under $VM_TOOLS" >&2; exit 1; }
  python3 "$SCRIPT_DIR/release_payload.py" check-pin "$ROOT/packaging/linux/vm-tools.json" "$tool" "$found"
  cp "$found" "$PREFIX/libexec/koala/$tool"
done
mkdir -p "$PREFIX/share/koala/broker-templates" "$PREFIX/share/koala/vm-templates"
cp "$ROOT/Configuration/broker-templates/"*.json "$ROOT/Configuration/broker-templates/README.md" \
  "$PREFIX/share/koala/broker-templates/"
for template in "$ROOT"/examples/*/template.json; do
  cp "$template" "$PREFIX/share/koala/vm-templates/$(basename "$(dirname "$template")").json"
done
cp "$ROOT/LICENSE" "$PREFIX/LICENSE"
python3 "$SCRIPT_DIR/release_payload.py" notice "$ROOT" "$BUILD/checkouts" "$GOMODCACHE_DIR" "$PREFIX/NOTICE" \
  "Swift standard library, Foundation and Dispatch ($(swift --version 2>&1 | head -1 | sed -n 's/.*Swift version \([^ ]*\).*/\1/p'))=/usr/share/swift/LICENSE.txt" \
  "ICU 76.1 (in Foundation)=$ROOT/packaging/linux/licenses/icu-76.1-LICENSE" \
  "=$ROOT/packaging/linux/vm-tools-NOTICE"
chmod -R u+rwX,go+rX,go-w "$PREFIX"
chmod 0755 "$PREFIX/bin/"* "$PREFIX/libexec/koala/"*
# The Linux R02K: every ELF file needs only the system libraries listed (by
# Ubuntu 24.04 package), and loads nothing from a build path.
python3 "$SCRIPT_DIR/release_payload.py" self-contained "$PREFIX" "$ROOT/packaging/linux/system-libraries.json"
# S04A1, S04A2B1: crash-test switches exist only in test builds.
bash "$SCRIPT_DIR/check-fault-free.sh" "$PREFIX/bin/"* "$PREFIX/libexec/koala/"* \
  || { echo "refusing: a shipped binary was built with crash-test switches" >&2; exit 1; }

# 3. install.json (L05D: trusting both release keys), the archive and its checksum.
TRUST=("$ROOT/packaging/trust/koala-release-1.json" "$ROOT/packaging/trust/koala-release-2.json")
python3 "$SCRIPT_DIR/release_payload.py" install-json "$PREFIX" "$VERSION" "$REFERENCE" "${TRUST[@]}"
ARCHIVE="$OUTPUT/koala-$VERSION-linux-amd64.tar.gz"
SHA="$(python3 "$SCRIPT_DIR/release_payload.py" archive "$STAGE" "$TOP" "$ARCHIVE")"
# L09E: the same payload as a Debian package.
DEB="$(bash "$SCRIPT_DIR/package-deb.sh" "$PREFIX" "$VERSION" "$ROOT/packaging/linux/system-libraries.json" "$OUTPUT")"
DEB_SHA="$(cut -d' ' -f1 "$DEB.sha256")"

# 4. The notes.
CHANGES=""
[[ -f "$ROOT/packaging/changes/$VERSION.md" ]] && CHANGES=$'\n'"$(cat "$ROOT/packaging/changes/$VERSION.md")"$'\n'
KEYS="$(python3 "$SCRIPT_DIR/release_payload.py" key-lines "${TRUST[@]}")"
# C66: and the trust store https needs (as the .deb Depends on it).
PACKAGES_LINE="$(python3 -c 'import json,sys;print(" ".join(sorted(set(json.load(open(sys.argv[1])).values()) | {"ca-certificates"})))' \
  "$ROOT/packaging/linux/system-libraries.json")"
pin() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]["version"])' "$ROOT/packaging/linux/vm-tools.json" "$1"; }
python3 "$SCRIPT_DIR/release_payload.py" render "$ROOT/packaging/release-notes-linux.md.in" "$OUTPUT/RELEASE_NOTES.md" \
  "CHANGES=$CHANGES" "VERSION=$VERSION" "SHA256=$SHA" "RUNTIME_REFERENCE=$REFERENCE" "KEYS=$KEYS" \
  "DEB=$(basename "$DEB")" "DEB_SHA256=$DEB_SHA" \
  "PACKAGES=$PACKAGES_LINE" "CH_VERSION=$(pin cloud-hypervisor)" "VIRTIOFSD_VERSION=$(pin virtiofsd)"
rm -rf "$STAGE"
printf '%s\n' "$ARCHIVE"
