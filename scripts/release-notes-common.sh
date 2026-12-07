#!/bin/bash
# R02U: render one release's notes for macOS and Linux together, from the two
# platforms' built files and this tree. Publishes nothing.
#   release-notes-common.sh --version V --mac-dir DIR --linux-dir DIR \
#     --mac-reference REG/REPO@sha256:D --linux-reference REG/REPO@sha256:D \
#     --tap OWNER/NAME --output FILE [--mac-trust FILE] [--changes FILE]
# MAC DIR holds koala-V-darwin-arm64.tar.gz and its .sha256 (package-release.sh);
# LINUX DIR holds koala-V-linux-amd64.tar.gz, koala_V_amd64.deb and their
# .sha256 files (package-release-linux.sh). Each .sha256 must match its file.
# The values package-release.sh and package-release-linux.sh put in their own
# notes are taken from the same places here, so nothing is retyped.
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"; ROOT="$(dirname "$SCRIPT_DIR")"
P=(python3 "$SCRIPT_DIR/release_payload.py")
VERSION="" MAC_DIR="" LINUX_DIR="" MAC_REF="" LINUX_REF="" TAP="" OUTPUT=""
MAC_TRUST="$ROOT/packaging/trust/koala-release-1.json"
CHANGES_FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2" ;; --mac-dir) MAC_DIR="$2" ;; --linux-dir) LINUX_DIR="$2" ;;
    --mac-reference) MAC_REF="$2" ;; --linux-reference) LINUX_REF="$2" ;; --tap) TAP="$2" ;;
    --output) OUTPUT="$2" ;; --mac-trust) MAC_TRUST="$2" ;; --changes) CHANGES_FILE="$2" ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
  shift 2
done
for pair in VERSION:version MAC_DIR:mac-dir LINUX_DIR:linux-dir MAC_REF:mac-reference \
            LINUX_REF:linux-reference TAP:tap OUTPUT:output; do
  name="${pair%%:*}"; [[ -n "${!name}" ]] || { echo "missing --${pair#*:}" >&2; exit 64; }
done
"${P[@]}" check-version "$VERSION" "$MAC_REF"
"${P[@]}" check-version "$VERSION" "$LINUX_REF"

# A file's sha256, refused unless its .sha256 names it and agrees.
checked() {
  local file="$1" recorded
  [[ -f "$file" && -f "$file.sha256" ]] || { echo "missing $file or $file.sha256" >&2; exit 1; }
  read -r recorded name < "$file.sha256"
  [[ "$name" == "$(basename "$file")" ]] || { echo "$file.sha256 names $name" >&2; exit 1; }
  local actual; actual="$(python3 -c 'import hashlib,sys;h=hashlib.sha256()
with open(sys.argv[1],"rb") as f:
    [h.update(b) for b in iter(lambda: f.read(1<<20), b"")]
print(h.hexdigest())' "$file")"
  [[ "$actual" == "$recorded" ]] || { echo "$file has sha256 $actual; its .sha256 says $recorded" >&2; exit 1; }
  printf '%s\n' "$actual"
}
MAC_SHA="$(checked "$MAC_DIR/koala-$VERSION-darwin-arm64.tar.gz")"
LINUX_SHA="$(checked "$LINUX_DIR/koala-$VERSION-linux-amd64.tar.gz")"
DEB="koala_${VERSION}_amd64.deb"
DEB_SHA="$(checked "$LINUX_DIR/$DEB")"

# As package-release.sh: the Mac's one release key.
KEY_ID="$(python3 -c 'import json,sys;print(next(iter(json.load(open(sys.argv[1])))))' "$MAC_TRUST")"
FINGERPRINT="$(python3 -c 'import base64,hashlib,json,sys;print(hashlib.sha256(base64.b64decode(next(iter(json.load(open(sys.argv[1])).values())))).hexdigest())' "$MAC_TRUST")"
# As package-release-linux.sh: both keys, the libraries and the VM tools' pins.
KEYS="$("${P[@]}" key-lines "$ROOT/packaging/trust/koala-release-1.json" "$ROOT/packaging/trust/koala-release-2.json")"
# C66: and the trust store https needs (as the .deb Depends on it).
PACKAGES_LINE="$(python3 -c 'import json,sys;print(" ".join(sorted(set(json.load(open(sys.argv[1])).values()) | {"ca-certificates"})))' \
  "$ROOT/packaging/linux/system-libraries.json")"
pin() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]["version"])' "$ROOT/packaging/linux/vm-tools.json" "$1"; }
# What changed, from packaging/changes/V.md (or --changes), as both platforms' scripts read it.
[[ -z "$CHANGES_FILE" || -f "$CHANGES_FILE" ]] || { echo "no such changes file: $CHANGES_FILE" >&2; exit 1; }
CHANGES_FILE="${CHANGES_FILE:-$ROOT/packaging/changes/$VERSION.md}"
CHANGES=""
[[ -f "$CHANGES_FILE" ]] && CHANGES=$'\n'"$(cat "$CHANGES_FILE")"$'\n'

"${P[@]}" render "$ROOT/packaging/release-notes-common.md.in" "$OUTPUT" \
  "CHANGES=$CHANGES" "VERSION=$VERSION" "TAP=$TAP" \
  "MAC_SHA256=$MAC_SHA" "MAC_RUNTIME_REFERENCE=$MAC_REF" "KEY_ID=$KEY_ID" "KEY_FINGERPRINT=$FINGERPRINT" \
  "LINUX_SHA256=$LINUX_SHA" "LINUX_RUNTIME_REFERENCE=$LINUX_REF" "KEYS=$KEYS" \
  "DEB=$DEB" "DEB_SHA256=$DEB_SHA" "PACKAGES=$PACKAGES_LINE" \
  "CH_VERSION=$(pin cloud-hypervisor)" "VIRTIOFSD_VERSION=$(pin virtiofsd)"
printf '%s\n' "$OUTPUT"
