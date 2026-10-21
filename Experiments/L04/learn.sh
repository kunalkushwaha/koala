#!/bin/bash
# L04A: learns the seccomp allow-lists of cloud-hypervisor and virtiofsd by
# running the L02 workloads on this host with both wrapped in `strace -ff -o`
# (one streamed file per thread: nothing is lost when containerization kills
# a process; `strace -c` summaries are, so they are not used)
# (LeanHarness: lifecycle, 64 MiB transfers, balloon, shares and their
# attacks; NetHarness: vhost-user networking). Writes the union of the
# syscalls seen to profiles/<process>.syscalls. Runs as the user, not in
# Docker. Prints PASS/FAIL lines and a RESULT line.
set -uo pipefail
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
L02="$HERE/../L02/.work"
WORK="$HERE/.work/learn"
BIN="$HERE/.work/bin"
pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
# Runtime roots hold the VMs' sockets; Unix socket paths must stay under 108
# bytes, so they live in the user's runtime directory (as the design's do).
RUNTIME="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/koala-l04"
rm -rf "$WORK" "$RUNTIME"; mkdir -p "$WORK/strace" "$RUNTIME"
# Learning runs under the constraints enforcement adds, so fallback paths are
# learned: cloud-hypervisor without io_uring (its operations bypass seccomp),
# virtiofsd with the setuid filter (which refuses openat2). Each runs through
# koala-confine with a permissive profile: the whole filesystem, /dev/kvm,
# and every syscall except those. strace traces the program, not the launcher's
# setup (it attaches after the exec; see the awk filter below).
[ -s "$BIN/all-syscalls.txt" ] || { check "syscall list" no "run build.sh"; echo "RESULT $pass passed, $fail failed"; exit 1; }
{ echo "rw /"; echo "rx /"; echo "dev /dev/kvm"; grep -v '^io_uring_' "$BIN/all-syscalls.txt" | sed 's/^/syscall /'; } > "$WORK/learn-cloud-hypervisor.profile"
{ echo "rw /"; echo "rx /"; echo "deny-setuid-modes"; sed 's/^/syscall /' "$BIN/all-syscalls.txt"; } > "$WORK/learn-virtiofsd.profile"
for p in cloud-hypervisor:"$L02/bin/cloud-hypervisor" virtiofsd:"$L02/virtiofsd/virtiofsd"; do
  name="${p%%:*}" real="${p#*:}"
  printf '#!/bin/sh\nexec /usr/bin/strace -ff -qq -o "%s/strace/%s.$$" "%s" --profile "%s" -- "%s" "$@"\n' \
    "$WORK" "$name" "$BIN/koala-confine" "$WORK/learn-$name.profile" "$real" > "$WORK/$name-learn"
  chmod +x "$WORK/$name-learn"
done
ALPINE="$(find "$L02/home" -name rootfs.ext4 | head -1)"
cp --sparse=always "$ALPINE" "$WORK/rootfs.ext4"
export CONTAINERIZATION_NO_VIRTIOFSD_SANDBOX=1   # L02C1: the only mode an unprivileged virtiofsd has here

L02B_DRAIN_ROUNDS=2 "$BIN/LeanHarness" --kernel "$L02/kernel/vmlinuz-x86_64" --initfs "$L02/initfs/initfs.ext4" \
  --rootfs "$WORK/rootfs.ext4" --ch "$WORK/cloud-hypervisor-learn" --virtiofsd "$WORK/virtiofsd-learn" \
  --runtime-root "$RUNTIME/lean" > "$WORK/lean.out" 2> "$WORK/lean.stderr"
grep -q "^RESULT 18 passed, 0 failed" "$WORK/lean.out" && check "LeanHarness under strace: 18/18" ok || check "LeanHarness under strace" no "$(grep -E '^(FAIL|RESULT)' "$WORK/lean.out" | head -3)"

python3 -c '
import socket, threading
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 5201)); s.listen(64)
def echo(c):
    while True:
        d = c.recv(65536)
        if not d: break
        c.sendall(d)
    c.close()
while True:
    c, _ = s.accept(); threading.Thread(target=echo, args=(c,), daemon=True).start()
' & echo_pid=$!
cp --sparse=always "$ALPINE" "$WORK/net-rootfs.ext4"; mkdir -p "$WORK/events"
"$BIN/NetHarness" --kernel "$L02/kernel/vmlinuz-x86_64" --initfs "$L02/initfs/initfs.ext4" \
  --rootfs "$WORK/net-rootfs.ext4" --ch "$WORK/cloud-hypervisor-learn" --runtime-root "$RUNTIME/net" \
  --koala-net "$L02/net/koala-net-vhost" --policy-allow "$HERE/../L02/net/policy-allow.json" \
  --policy-deny "$HERE/../L02/net/policy-deny.json" --events-dir "$WORK/events" > "$WORK/net.out" 2> "$WORK/net.stderr"
kill $echo_pid 2>/dev/null
# The privilege check is about the container run (no /dev/net/tun there); on the host /dev/net/tun exists.
net_fails="$(grep '^FAIL' "$WORK/net.out" | grep -v 'no privilege')"
grep -q "^RESULT" "$WORK/net.out" && [ -z "$net_fails" ] \
  && check "NetHarness under strace: every check but the container-only privilege check" ok \
  || check "NetHarness under strace" no "${net_fails:-no RESULT line, see $WORK/net.stderr}"

mkdir -p "$HERE/profiles"
for p in cloud-hypervisor:"$L02/bin/cloud-hypervisor" virtiofsd:"$L02/virtiofsd/virtiofsd"; do
  name="${p%%:*}" real="${p#*:}"
  files=$(ls "$WORK"/strace/$name.* 2>/dev/null | wc -l)
  # Every traced call starts its line: "name(args) = result". Only what the
  # program called after koala-confine's execve counts: drop each thread
  # file's lines up to the program's execve, and the launcher's setup calls.
  # Only the launcher's own thread file holds its execve; the program's other
  # threads' files are the program's from their first line.
  for f in "$WORK"/strace/$name.*; do
    if grep -q '^execve(' "$f"; then
      awk -v prog="$real" 'started {print} index($0, "execve(\"" prog "\"") == 1 {started = 1}' "$f"
    else
      cat "$f"
    fi
  done 2>/dev/null | sed -n 's/^\([a-z0-9_]*\)(.*/\1/p' | grep -v '^landlock_' | sort -u > "$HERE/profiles/$name.syscalls"
  count=$(wc -l < "$HERE/profiles/$name.syscalls")
  [ "$count" -gt 10 ] && check "$name: $count syscalls learned from $files traced threads" ok || check "$name syscalls" no "$count from $files files"
done
rm -rf "$WORK/strace"   # large; the profiles keep what was learned
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
