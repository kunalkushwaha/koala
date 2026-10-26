#!/bin/bash
# L02A (ADR 0006): fetches Cloud Hypervisor v52.0 (containerization 0.47.0's
# pin) as the release's static x86_64 binary and checks its SHA-256.
#
# The release publishes no checksums. The x86_64 pin below was taken on
# 2026-10-21 from the same release whose aarch64 asset matches containerization's
# own pin (bf004ddc...b3b1, Makefile CLOUD_HYPERVISOR_SHA256), checked at the
# same time. Prints one PASS/FAIL line per check and a RESULT line.
set -euo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}/bin"
BASE="https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v52.0"
X86_SHA="829af01ff075bb96c4f183905134c453a88d68cbabdc6b87df21098842581ee9"
UPSTREAM_AARCH64_SHA="bf004ddc1a148f47caa87ac49a783b8dbd6bf9bc27abe522ed197df7b982d3b1"

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
digest() { sha256sum "$1" | awk '{print $1}'; }

mkdir -p "$WORK"
fetch() { [ -f "$WORK/$2" ] || { curl -fsSL "$BASE/$1" -o "$WORK/$2.partial" && mv "$WORK/$2.partial" "$WORK/$2"; }; }
fetch cloud-hypervisor-static-aarch64 .cloud-hypervisor-aarch64
fetch cloud-hypervisor-static cloud-hypervisor
[ "$(digest "$WORK/.cloud-hypervisor-aarch64")" = "$UPSTREAM_AARCH64_SHA" ] \
  && check "release aarch64 asset matches containerization's pin" ok \
  || check "release aarch64 asset matches containerization's pin" no "$(digest "$WORK/.cloud-hypervisor-aarch64")"
[ "$(digest "$WORK/cloud-hypervisor")" = "$X86_SHA" ] \
  && check "cloud-hypervisor x86_64 sha256" ok || check "cloud-hypervisor x86_64 sha256" no "$(digest "$WORK/cloud-hypervisor")"
chmod 0755 "$WORK/cloud-hypervisor"
version="$("$WORK/cloud-hypervisor" --version 2>&1 || true)"
[[ "$version" == *"v52.0"* ]] && check "cloud-hypervisor reports v52.0 ($version)" ok || check "cloud-hypervisor version" no "$version"
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
