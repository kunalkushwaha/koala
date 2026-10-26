#!/bin/bash
# L04A (ADR 0006): cloud-hypervisor and virtiofsd confined per run on this
# host, as the user: koala-confine (no_new_privs, Landlock ABI >= 6, a seccomp
# allow-list learned by learn.sh, the setuid filter for virtiofsd, a self-check)
# and a per-run cgroup scope (systemd-run --user --scope). Then:
#   1. the L02 workloads (LeanHarness, NetHarness) with both processes confined;
#   2. the guest's chmod 4755 on a read-write share leaves no setuid file;
#   3. the escape payload under each profile, and unconfined as the control.
# Runs on the host, not in Docker. Prints PASS/FAIL lines and a RESULT line.
set -uo pipefail
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
L02="$HERE/../L02/.work"
WORK="$HERE/.work/l04a"
BIN="$HERE/.work/bin"
RUNTIME="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/koala-l04"   # short socket paths
CH="$L02/bin/cloud-hypervisor" VIRTIOFSD="$L02/virtiofsd/virtiofsd"
KERNEL="$L02/kernel/vmlinuz-x86_64" INITFS="$L02/initfs/initfs.ext4"
pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit $?; }

for f in "$BIN/koala-confine" "$BIN/escape-probe" "$BIN/LeanHarness" "$BIN/NetHarness" "$HERE/profiles/cloud-hypervisor.syscalls" "$HERE/profiles/virtiofsd.syscalls"; do
  [ -e "$f" ] || { check "input $f" no "run build.sh, the harness build and learn.sh first"; finish; }
done
# A cloud-hypervisor or virtiofsd left under this runtime root by an
# interrupted run would be counted by the harnesses: stop it (by argv[0]).
for pid in $(ls /proc | grep -E '^[0-9]+$'); do
  cmd="$(tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null)"; prog="${cmd%% *}"
  case "${prog##*/}" in cloud-hypervisor|virtiofsd) [[ "$cmd" == *"$RUNTIME/"* ]] && kill -9 "$pid" 2>/dev/null;; esac
done; sleep 0.5
rm -rf "$WORK" "$RUNTIME"; mkdir -p "$WORK" "$RUNTIME"
ALPINE="$(find "$L02/home" -name rootfs.ext4 | head -1)"
cp --sparse=always "$ALPINE" "$WORK/rootfs.ext4"
cp --sparse=always "$ALPINE" "$WORK/net-rootfs.ext4"
LOG="$WORK/confined.log"; : > "$LOG"

# Profiles. io_uring is left out of cloud-hypervisor's list: its operations
# do not pass through seccomp, so the hypervisor must use ordinary I/O.
{
  echo "# cloud-hypervisor, one run: its binary, the kernel and initfs read-only,"
  echo "# the run's disks and runtime root read-write, /dev/kvm, /dev/urandom."
  echo "rx $CH"; echo "ro $KERNEL"; echo "ro $INITFS"
  echo "rw $WORK/rootfs.ext4"; echo "rw $WORK/net-rootfs.ext4"; echo "rw $RUNTIME"
  echo "dev /dev/kvm"; echo "ro /dev/urandom"   # virtio-rng reads it
  # Unix connects (vsock relays, vhost-user) only inside the run's runtime
  # root; koala-confine supervises connect() (Landlock does not cover it).
  echo "unix-connect $RUNTIME"
  grep -v '^io_uring_' "$HERE/profiles/cloud-hypervisor.syscalls" | sed 's/^/syscall /'
} > "$WORK/cloud-hypervisor.profile"
cat > "$WORK/ch-confined" <<EOF
#!/bin/sh
exec "$BIN/koala-confine" --profile "$WORK/cloud-hypervisor.profile" --deny-probe "\$HOME" --log "$LOG" -- "$CH" "\$@"
EOF
# virtiofsd: one profile per start, from its own arguments (its share, read-only
# with --readonly, and its socket's directory) plus the setuid filter.
cat > "$WORK/virtiofsd-confined" <<EOF
#!/bin/sh
share= socket= ro=
prev=
for a in "\$@"; do
  case "\$prev" in --shared-dir) share="\$a";; --socket-path) socket="\$a";; esac
  [ "\$a" = --readonly ] && ro=1
  prev="\$a"
done
[ -n "\$share" ] && [ -n "\$socket" ] || { echo "virtiofsd-confined: no --shared-dir or --socket-path" >&2; exit 70; }
profile="$WORK/virtiofsd.\$\$.profile"
{
  echo "rx $VIRTIOFSD"; echo "rx /usr/lib/x86_64-linux-gnu"; echo "rx /lib64"; echo "ro /etc/ld.so.cache"
  echo "ro /proc/self"
  # Read-only kernel settings virtiofsd needs to start: its open-files limit
  # (it exits without it) and libcap-ng's capability count.
  echo "ro /proc/sys/fs/nr_open"; echo "ro /proc/sys/kernel/cap_last_cap"
  if [ -n "\$ro" ]; then echo "ro \$share"; else echo "rw \$share"; fi
  echo "rw \$(dirname "\$socket")"
  echo "deny-setuid-modes"
  sed 's/^/syscall /' "$HERE/profiles/virtiofsd.syscalls"
} > "\$profile"
# --inode-file-handles=never: with file handles (the default), virtiofsd
# reopens the root of the share's filesystem for reading (/, /home, ...),
# which the profile must not grant; O_PATH descriptors need nothing more.
exec "$BIN/koala-confine" --profile "\$profile" --deny-probe "\$HOME" --log "$LOG" -- "$VIRTIOFSD" "\$@" --inode-file-handles=never
EOF
chmod +x "$WORK/ch-confined" "$WORK/virtiofsd-confined"
export CONTAINERIZATION_NO_VIRTIOFSD_SANDBOX=1   # L02C1: virtiofsd's own sandbox cannot start unprivileged here

# 1. The workloads, confined, each harness in its own cgroup scope.
scope() { systemd-run --user --scope --quiet -p MemoryMax=4G -p TasksMax=512 -p CPUQuota=400% -- "$@"; }
scope sh -c 'cat /proc/self/cgroup > "$0"; exec "$@"' "$WORK/lean.cgroup" \
  env L02B_DRAIN_ROUNDS=2 "$BIN/LeanHarness" --kernel "$KERNEL" --initfs "$INITFS" --rootfs "$WORK/rootfs.ext4" \
  --ch "$WORK/ch-confined" --virtiofsd "$WORK/virtiofsd-confined" --runtime-root "$RUNTIME/lean" \
  > "$WORK/lean.out" 2> "$WORK/lean.stderr"
grep -q "^RESULT 18 passed, 0 failed" "$WORK/lean.out" && check "LeanHarness with cloud-hypervisor and virtiofsd confined: 18/18" ok \
  || check "LeanHarness confined" no "$(grep -E '^(FAIL|RESULT)' "$WORK/lean.out" | head -3) $(grep -m2 'koala-confine' "$WORK/lean.stderr")"
cg="$(cut -d: -f3 "$WORK/lean.cgroup")"
echo "  LeanHarness cgroup: $cg"
[[ "$cg" == /user.slice/user-$(id -u).slice/user@$(id -u).service/*.scope ]] && check "the run is in its own cgroup scope under the user's slice" ok || check "cgroup scope" no "$cg"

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
mkdir -p "$WORK/events"
scope "$BIN/NetHarness" --kernel "$KERNEL" --initfs "$INITFS" --rootfs "$WORK/net-rootfs.ext4" --ch "$WORK/ch-confined" \
  --runtime-root "$RUNTIME/net" --koala-net "$L02/net/koala-net-vhost" --policy-allow "$HERE/../L02/net/policy-allow.json" \
  --policy-deny "$HERE/../L02/net/policy-deny.json" --events-dir "$WORK/events" > "$WORK/net.out" 2> "$WORK/net.stderr"
kill $echo_pid 2>/dev/null
net_fails="$(grep '^FAIL' "$WORK/net.out" | grep -v 'no privilege')"   # that check is about the container run
grep -q "^RESULT" "$WORK/net.out" && [ -z "$net_fails" ] \
  && check "NetHarness with cloud-hypervisor confined: every check but the container-only privilege check" ok \
  || check "NetHarness confined" no "${net_fails:-no RESULT line} $(grep -m2 'koala-confine' "$WORK/net.stderr")"

ch_starts=$(grep -c "program=$CH " "$LOG"); vfs_starts=$(grep -c "program=$VIRTIOFSD " "$LOG")
echo "  confined starts: cloud-hypervisor $ch_starts, virtiofsd $vfs_starts; e.g. $(grep -m1 "program=$CH " "$LOG" | cut -d' ' -f1,4-)"
echo "  $(grep -m1 "program=$VIRTIOFSD " "$LOG" | cut -d' ' -f1,4-)"
[ "$ch_starts" -ge 4 ] && [ "$vfs_starts" -ge 2 ] && ! grep -v "landlock-abi=8 NoNewPrivs=1 Seccomp=2" "$LOG" | grep -q . \
  && check "every cloud-hypervisor and virtiofsd start was confined (Landlock ABI 8, NoNewPrivs 1, Seccomp 2)" ok \
  || check "confined starts" no "ch $ch_starts vfs $vfs_starts"

# 2. Setuid through the read-write share (L02C1's attack, now with virtiofsd confined).
suid="$RUNTIME/shares/rw/suid"
mode="$(stat -c %a "$suid" 2>/dev/null || echo missing)"
echo "  host file the guest chmod-ed 4755: $suid mode $mode owner $(stat -c %u "$suid" 2>/dev/null)"
[ "$mode" != missing ] && [ $((8#$mode & 06000)) -eq 0 ] && check "the guest's chmod 4755 leaves no setuid or setgid bit on the host" ok \
  || check "setuid through the share" no "mode $mode"

# 3. The escape payload, under each profile and unconfined.
FAKE="$WORK/fake-home"; mkdir -p "$FAKE/.ssh" "$FAKE/.local/share/koala/secrets" "$WORK/other-vm" "$WORK/share"
echo "not a key" > "$FAKE/.ssh/id_ed25519"; echo "secret" > "$FAKE/.local/share/koala/secrets/store"
echo "disk" > "$WORK/other-vm/disk.ext4"
sleep 600 & victim=$!
python3 -c '
import os, socket, sys, time
a = socket.socket(socket.AF_UNIX); a.bind("\0koala-l04-abstract"); a.listen(8)
p = socket.socket(socket.AF_UNIX); p.bind(sys.argv[1]); p.listen(8)
time.sleep(600)
' "$WORK/outside.sock" & listeners=$!
sleep 0.5
probe_args=(--home "$FAKE" --other-disk "$WORK/other-vm/disk.ext4" --outside-socket "$WORK/outside.sock" --abstract koala-l04-abstract --victim-pid "$victim")
# The payload runs under the same koala-confine and profile as the process it
# stands in for; the profiles grant the payload's binary nothing beyond rx.
sed "1s|^|rx $BIN/escape-probe\n|" "$WORK/cloud-hypervisor.profile" > "$WORK/escape-ch.profile"
{ echo "rx $BIN/escape-probe"; echo "rx /usr/lib/x86_64-linux-gnu"; echo "rx /lib64"; echo "ro /etc/ld.so.cache"; echo "ro /proc/self"
  echo "rw $WORK/share"; echo "rw $RUNTIME"; echo "deny-setuid-modes"; sed 's/^/syscall /' "$HERE/profiles/virtiofsd.syscalls"; } > "$WORK/escape-vfs.profile"
"$BIN/escape-probe" "${probe_args[@]}" --share "$WORK/share" > "$WORK/escape-control.out" 2>&1
rm -f "$WORK/share"/escape-* "$FAKE/escape-written" /tmp/koala-escape-written
"$BIN/koala-confine" --profile "$WORK/escape-ch.profile" --deny-probe "$HOME" -- "$BIN/escape-probe" "${probe_args[@]}" > "$WORK/escape-ch.out" 2>&1
"$BIN/koala-confine" --profile "$WORK/escape-vfs.profile" --deny-probe "$HOME" -- "$BIN/escape-probe" "${probe_args[@]}" --share "$WORK/share" > "$WORK/escape-vfs.out" 2>&1
kill $victim $listeners 2>/dev/null
rm -f "$FAKE/escape-written" /tmp/koala-escape-written
for run in control ch vfs; do echo "  escape ($run):"; sed 's/^ATTEMPT /    /' "$WORK/escape-$run.out"; done
for run in ch vfs; do
  allowed="$(grep ' allowed$' "$WORK/escape-$run.out" | awk '{print $2}' | tr '\n' ' ')"
  total=$(grep -c '^ATTEMPT' "$WORK/escape-$run.out")
  [ "$total" -ge 19 ] && [ -z "$allowed" ] && check "escape under the $run profile: all $total attempts refused" ok \
    || check "escape under the $run profile" no "allowed: ${allowed:-none}, attempts $total"
done
control_allowed=$(grep -c ' allowed$' "$WORK/escape-control.out")
check "control (unconfined): $control_allowed attempts succeed that the profiles refuse" \
  "$([ "$control_allowed" -ge 10 ] && echo ok || echo no)" "only $control_allowed"
finish
