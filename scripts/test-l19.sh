#!/bin/bash
# L19: a networked VM's network device has no offloads, read from inside a
# real guest on KVM. koala-net's vhost-user device offers only MAC,
# PROTOCOL_FEATURES and VERSION_1, so the guest's virtio-net driver must have
# negotiated exactly bits 5 and 32 (PROTOCOL_FEATURES is vhost-user's own and
# never reaches the guest): no checksum, TSO, UFO or USO offload, so every
# frame is whole and checksummed before koala-net reads it.
#   1. A lean VM with the internet on is created and started.
#   2. The guest has one virtio network device (virtio device ID 1).
#   3. Its negotiated features are exactly bits 5 and 32.
#   4. None of the offload bits is set (each named).
#   5. eth0 is up, so the device is in use, not just present.
# Uses the installed `koala` (or $KOALA). Prints one PASS or FAIL line per
# check and a RESULT line; the VM is removed at the end.
#   test-l19.sh
set -uo pipefail
KOALA="${KOALA:-koala}"
VM="l19-offloads-$$"
passed=0; failed=0
check() { if [ "$1" = 0 ]; then echo "PASS $2"; passed=$((passed+1)); else echo "FAIL $2${3:+ -- $3}"; failed=$((failed+1)); fi; }
cleanup() { "$KOALA" stop "$VM" --wait >/dev/null 2>&1; "$KOALA" rm "$VM" --wait >/dev/null 2>&1; }
trap cleanup EXIT

out=$("$KOALA" create "$VM" --image docker.io/library/alpine:3.21 --wait -- sleep 600 2>&1 \
      && "$KOALA" start "$VM" --wait 2>&1); rc=$?
check $rc "a lean VM with the internet on starts" "$(tail -1 <<<"$out")"
if [ $rc != 0 ]; then echo "RESULT $passed passed, $failed failed"; exit 1; fi

# One line per virtio device: "ID FEATURES" (features: one 0/1 per bit, bit 0 first).
devices=$("$KOALA" exec "$VM" -- sh -c \
  'for d in /sys/bus/virtio/devices/*; do echo "$(cat $d/device) $(cat $d/features)"; done' 2>/dev/null)
net=$(awk '$1 == "0x0001" { print $2 }' <<<"$devices")
[ "$(grep -c . <<<"$net")" = 1 ]; check $? "the guest has one virtio network device" "$devices"

set_bits=$(python3 -I -c '
import sys
bits = sys.argv[1].strip()
print(" ".join(str(i) for i, c in enumerate(bits) if c == "1"))' "$net")
[ "$set_bits" = "5 32" ]
check $? "its negotiated features are exactly MAC (bit 5) and VERSION_1 (bit 32)" "bits set: ${set_bits:-none}"

offered=""
for pair in CSUM:0 GUEST_CSUM:1 GUEST_TSO4:7 GUEST_TSO6:8 GUEST_ECN:9 GUEST_UFO:10 HOST_TSO4:11 \
            HOST_TSO6:12 HOST_ECN:13 HOST_UFO:14 GUEST_USO4:54 GUEST_USO6:55 HOST_USO:56; do
  name=${pair%%:*}; bit=${pair##*:}
  [ "${net:$bit:1}" = 1 ] && offered="$offered $name"
done
[ -z "$offered" ]; check $? "no checksum, TSO, UFO or USO offload is negotiated" "negotiated:$offered"

link=$("$KOALA" exec "$VM" -- ip -o link show eth0 2>/dev/null | grep "eth0")
grep -q "LOWER_UP" <<<"$link"; check $? "eth0 is up" "$link"

echo "RESULT $passed passed, $failed failed"
[ $failed = 0 ]
