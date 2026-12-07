#!/bin/bash
# L09E: the Debian package of a Linux release payload. package-release-linux.sh
# runs it on the payload it has just checked (PREFIX: bin/, libexec/koala/,
# share/koala/, LICENSE, NOTICE). Files go to /usr/lib/koala, unchanged, so
# share/koala/install.json still verifies them; /usr/bin/koala links to
# /usr/lib/koala/bin/koala (the CLI finds its payload through the link).
# Depends: the system libraries the payload needs (system-libraries.json's
# packages), systemd with a user bus (Koala's manager is a systemd user
# service), and ca-certificates (C66: the trust store every https fetch
# checks: template update, image pulls, the broker; Recommends alone left
# it out with --no-install-recommends). L09F: /etc/apparmor.d/koala, loaded
# on install and unloaded on removal. Deterministic: one fixed time, root
# ownership.
#   package-deb.sh PREFIX VERSION LIBRARIES OUTPUT_DIR
# Output: OUTPUT_DIR/koala_VERSION_amd64.deb (+ .sha256), its path printed.
set -euo pipefail
PREFIX="$1"; VERSION="$2"; LIBRARIES="$3"; OUTPUT="$4"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
FIXED_TIME=1759276800  # release_payload.py's FIXED_MTIME
# Debian orders "~" before anything: 0.1.0~preview.12 sorts before 0.1.0.
DEB_VERSION="$(printf %s "$VERSION" | sed 's/-/~/')"
ROOT="$OUTPUT/deb-root"
rm -rf "$ROOT"
mkdir -p "$ROOT/usr/lib" "$ROOT/usr/bin" "$ROOT/usr/share/doc/koala" "$ROOT/DEBIAN" "$ROOT/etc/apparmor.d"
cp -a "$PREFIX" "$ROOT/usr/lib/koala"
ln -s ../lib/koala/bin/koala "$ROOT/usr/bin/koala"
# L09F: the AppArmor profile that lets the package's koala-confine use user
# namespaces (L10B: only it; a conffile; loaded by postinst, unloaded by prerm).
install -m 0644 "$SCRIPT_DIR/../packaging/linux/apparmor/koala" "$ROOT/etc/apparmor.d/koala"
echo /etc/apparmor.d/koala >"$ROOT/DEBIAN/conffiles"
cat >"$ROOT/usr/share/doc/koala/copyright" <<'EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: koala

Files: *
Copyright: the Koala authors
License: Apache-2.0
 The full licence is /usr/lib/koala/LICENSE. The third-party software in the
 package, and its licences, are listed in /usr/lib/koala/NOTICE.
EOF
DEPENDS="$(python3 -c 'import json,sys;print(", ".join(sorted(set(json.load(open(sys.argv[1])).values()) | {"systemd", "dbus-user-session", "ca-certificates"})))' "$LIBRARIES")"
SIZE="$(du -sk --apparent-size "$ROOT/usr" | cut -f1)"
cat >"$ROOT/DEBIAN/control" <<EOF
Package: koala
Version: $DEB_VERSION
Architecture: amd64
Maintainer: Koala <kunal.kushwaha@gmail.com>
Installed-Size: $SIZE
Depends: $DEPENDS
Recommends: libsecret-1-0, apparmor
Section: admin
Priority: optional
Homepage: https://kunalkushwaha.github.io/homebrew-koala/
Description: Run AI agents and other Linux workloads in lightweight VMs
 Koala runs AI agents, services, jobs and development environments, each in
 its own lightweight VM with its own kernel, on KVM with Cloud Hypervisor. This package installs the koala command;
 each user then runs "koala system install" to start Koala as a systemd
 user service.
EOF
# One line after install, as apt shows it; nothing to do for the users. The
# AppArmor profile is loaded when AppArmor is on (a failure leaves Koala
# working without namespaces, as `koala system check` then says).
cat >"$ROOT/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
  if command -v apparmor_parser >/dev/null 2>&1 && [ -d /sys/kernel/security/apparmor ]; then
    apparmor_parser -r -W /etc/apparmor.d/koala || echo "koala: the AppArmor profile did not load; Koala runs without namespaces"
    # L10B: 0.1.0-preview.12 and .13 also loaded a koala-manager profile,
    # which the file no longer defines; replacing the file keeps it loaded.
    printf koala-manager > /sys/kernel/security/apparmor/.remove 2>/dev/null || true
  fi
  echo "Koala is installed. Each user runs: koala system install"
  echo "(after an upgrade too; before removing the package: koala system uninstall)"
fi
POSTINST
cat >"$ROOT/DEBIAN/prerm" <<'PRERM'
#!/bin/sh
set -e
if [ "$1" = remove ] && command -v apparmor_parser >/dev/null 2>&1 && [ -d /sys/kernel/security/apparmor ]; then
  apparmor_parser -R /etc/apparmor.d/koala 2>/dev/null || true
  printf koala-manager > /sys/kernel/security/apparmor/.remove 2>/dev/null || true
fi
PRERM
chmod 0755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/prerm"
find "$ROOT" -exec touch -h -d "@$FIXED_TIME" {} +
# (L09H) The file is named with the release's version, not the package's:
# GitHub's release assets turn "~" into ".", which would break the .sha256
# file and the notes' commands. The package inside keeps $DEB_VERSION.
DEB="$OUTPUT/koala_${VERSION}_amd64.deb"
SOURCE_DATE_EPOCH="$FIXED_TIME" dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$DEB" >/dev/null
rm -rf "$ROOT"
(cd "$OUTPUT" && sha256sum "$(basename "$DEB")" >"$(basename "$DEB").sha256")
printf '%s\n' "$DEB"
