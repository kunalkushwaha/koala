#!/bin/bash
# L02A (ADR 0006): boots VMs on this host's KVM through Cloud Hypervisor with
# upstream cctl, as an unprivileged user (UID 1000, the kvm group, no root),
# and checks the guest. Each check boots a fresh VM. Prints one PASS/FAIL line
# per check and a RESULT line.
set -uo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
WORK="${L02_WORK:-$HERE/.work}"
BASE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
RUNNER="koala-l02-runner:1"
GUEST_IMAGE="docker.io/library/alpine:3.20"
KVM_GID="$(stat -c %g /dev/kvm)"

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }

# The runner: the pinned Swift image plus the libraries cctl links against.
printf 'FROM %s\nRUN apt-get update -qq && apt-get install -y -qq libarchive13t64 libbz2-1.0 liblzma5 libssl3t64 e2fsprogs >/dev/null\n' "$BASE" \
  | docker build -q -t "$RUNNER" - >/dev/null || { echo "FAIL runner image"; echo "RESULT 0 passed, 1 failed"; exit 1; }

mkdir -p "$WORK/home"; chmod 0777 "$WORK/home"
# Runs `cctl run ... -- ARGS` in a fresh VM; prints the guest output; returns cctl's exit status.
# containerization's CHVirtualMachineManager defaults its runtime root to
# /run/containerization/ch, a root-owned path, and cctl does not expose the
# option. The container prepares that one directory for UID 1000 as root, then
# drops to UID 1000 (kvm group only) before cctl starts; the VM never runs as
# root. Koala passes a user-owned runtime root instead (L07).
#
# cctl run attaches the guest process's stdio only when it has a terminal (it
# calls setTerminalIO; without one the process's I/O is left unattached), so
# guest() gives it a pseudo-terminal with script(1). Terminal mode merges
# stderr into stdout and ends lines with CRLF; the CRs are stripped. Koala wires
# stdio itself (L02B).
guest() {
  local command="/work/cctl/cctl run --id l02a-$RANDOM --no-network --kernel /work/kernel/vmlinuz-x86_64"
  command+=" --initfs /work/initfs/initfs.ext4 --ch-binary /work/bin/cloud-hypervisor -i $GUEST_IMAGE"
  for argument in "$@"; do command+=" $(printf '%q' "$argument")"; done
  docker run --rm -i --device /dev/kvm -e HOME=/work/home -v "$WORK":/work "$RUNNER" bash -c '
    mkdir -p /run/containerization && chown 1000:1000 /run/containerization
    exec setpriv --reuid 1000 --regid 1000 --groups '"$KVM_GID"' -- script -qefc "$1" /dev/null' koala "$command" \
    | tr -d '\r' | grep -v ' debug com.apple.containerization: '  # cctl's own log lines share the terminal
  return "${PIPESTATUS[0]}"
}

identity="$(docker run --rm --device /dev/kvm "$RUNNER" setpriv --reuid 1000 --regid 1000 --groups "$KVM_GID" -- sh -c 'id -u; id -G; test -w /dev/kvm && echo kvm-writable')"
[ "$(echo "$identity" | sed -n 1p)" = 1000 ] && [ "$(echo "$identity" | sed -n 2p)" = "1000 $KVM_GID" ] \
  && [ "$(echo "$identity" | sed -n 3p)" = kvm-writable ] \
  && check "cctl runs as UID 1000 with only the kvm group, and can open /dev/kvm" ok \
  || check "unprivileged identity" no "$(echo $identity)"

out="$(guest uname -srm 2>"$WORK/boot-1.stderr")"; status=$?
echo "guest uname: $out"
[ $status -eq 0 ] && [[ "$out" == "Linux 6.18.60"*"x86_64"* ]] && check "VM boots; guest kernel is Linux 6.18.60 x86_64" ok \
  || check "VM boots; guest kernel is Linux 6.18.60 x86_64" no "status $status, see $WORK/boot-1.stderr"

out="$(guest cat /proc/cmdline 2>"$WORK/boot-2.stderr")"; status=$?
echo "guest cmdline: $out"
[ $status -eq 0 ] && [ -n "$out" ] && check "guest command output reaches the host" ok || check "guest command output" no "status $status"

out="$(guest sh -c 'echo to-stderr >&2; exit 7' 2>"$WORK/boot-3.stderr")"; status=$?
[ $status -eq 7 ] && check "a guest exit status of 7 is reported exactly" ok || check "guest exit status" no "got $status"
[[ "$out" == *"to-stderr"* ]] && check "guest stderr reaches the host (terminal stream)" ok || check "guest stderr reaches the host" no "'$out'"

# The terminal echoes the input itself, so the guest transforms it: only the
# guest can produce the upper-case line.
out="$(printf 'koala-stdin-check\n' | guest tr a-z A-Z 2>"$WORK/boot-4.stderr")"; status=$?
[ $status -eq 0 ] && [[ "$out" == *"KOALA-STDIN-CHECK"* ]] && check "host stdin reaches the guest process" ok || check "host stdin reaches the guest process" no "status $status, output '$out'"

echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
