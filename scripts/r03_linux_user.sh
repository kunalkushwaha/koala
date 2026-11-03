#!/bin/bash
# R03 (#258): the parts of test-r03-linux.sh that run as the user, through
# the installed manager and the real CLI. Each prints tagged lines that
# validate_r03.py reads:
#   sample MEASURE MILLISECONDS [RUN]   one timed CLI call (RUN: its run ID)
#   result MEASURE EXIT [DETAIL]        a call's outcome, kept for the checks
#   run NAME RUN                        a VM's current run, for the sampler
#   kernel MEASURE SECONDS              (L18) the guest kernel's boot time
#   analyze LINE                        (L18) the full guest's systemd-analyze
#
#   r03_linux_user.sh setup | lean | full | up NAME | down NAME | disks | func
set -uo pipefail
cd ~
K=payload/bin/koala
PIN=$(cat pin); REGISTRY=$(cat registry); IMAGE=$REGISTRY/tools/busybox:v1
CONFIG=$(find ~/.config ~/.local -name manager.json 2>/dev/null | head -1)
LEAN="--image $IMAGE --cpus 1 --memory 256 --disk 1024 --no-internet"
FULL="--catalog ubuntu-24.04 --cpus 2 --memory 1024 --disk 8192 --no-internet"

now() { date +%s%N; }
# timed MEASURE CMD...: one sample, its exit, and the VM's run when named.
timed() {
  local measure=$1; shift
  local t0 t1 rc
  t0=$(now); "$@" >>calls.log 2>&1; rc=$?; t1=$(now)
  echo "sample $measure $(( (t1 - t0) / 1000000 ))"
  echo "result $measure $rc"
  return $rc
}
run_id() {
  $K inspect "$1" --json 2>/dev/null | python3 -c "import json,sys; v=json.load(sys.stdin); print((v.get('vm', v)).get('currentRunId') or '')"
}
# A start's own timing: when the CLI began, for the audit record's phases.
start_timed() {  # MEASURE NAME
  local t0 rc
  t0=$(now)
  timed "$1" $K start "$2" --wait --timeout 900; rc=$?
  local run; run=$(run_id "$2")
  echo "startclock $1 $run $(python3 -c "print(f'{$t0/1e9:.3f}')")"
  kernel_time "$1" "$2"
  return $rc
}

# L18 (#308): the kernel's boot time, from the console's timestamped line
# (the kernel has PRINTK_TIME), through the CLI: the run's console as
# `koala logs --serial` prints it (the last boot's line).
kernel_time() {  # MEASURE NAME
  local line
  line=$($K logs "$2" --serial 2>/dev/null | tr -d '\r' | grep -a 'Freeing unused kernel image (initmem)' | tail -n 1)
  [ -n "$line" ] && echo "kernel $1 $(sed -E 's/^\[ *([0-9.]+)\].*/\1/' <<<"$line")"
}
# L18: where a full guest's userspace time goes, once per run.
analyze() {  # NAME
  local c
  for c in "systemd-analyze" "systemd-analyze blame --no-pager | head -20" \
           "systemd-analyze critical-chain --no-pager"; do
    $K exec "$1" -- systemd-run --wait --pipe --quiet /bin/sh -c "$c" 2>&1 | sed 's/^/analyze /'
  done
}

part_setup() {
  $K system install --registry-leaf-sha256 "$PIN" >/dev/null
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c['registryLeafSHA256']=sys.argv[2]; json.dump(c, open(sys.argv[1],'w'), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  systemctl --user restart koala-manager.service
  for i in $(seq 100); do [ -S "$XDG_RUNTIME_DIR/koala/manager.sock" ] && break; sleep 0.2; done
  echo "result setup $?"
  $K version 2>&1 | head -3 | sed 's/^/version /'
}

# One lean VM: a cold start, then 20 warm starts and stops, each start
# followed by one timed `exec -- /bin/sh -c true`.
part_lean() {
  timed create.lean $K create lean1 $LEAN --wait
  start_timed lean.start.cold lean1
  timed lean.stop.cold $K stop lean1 --wait --timeout 300
  for i in $(seq 20); do
    start_timed lean.start.warm lean1
    timed lean.exec.single $K exec lean1 -- /bin/sh -c true
    timed lean.stop $K stop lean1 --wait --timeout 300
  done
}

# One full VM: a cold start, then 10 warm starts and stops (Docker active
# at readiness; no container running at the stop).
part_full() {
  timed create.full $K create full1 $FULL --wait --timeout 600
  start_timed full.start.cold full1
  timed full.stop.cold $K stop full1 --wait --timeout 300
  for i in $(seq 10); do
    start_timed full.start.warm full1
    timed full.exec.single $K exec full1 -- /bin/sh -c true
    [ "$i" = 10 ] && analyze full1
    timed full.stop $K stop full1 --wait --timeout 300
  done
}

# L18: where a lean guest's memory goes, from inside (after 60 s idle).
part_meminfo() {
  $K start lean1 --wait --timeout 300 >>calls.log 2>&1; echo "result meminfo.start $?"
  sleep 60
  $K exec lean1 -- /bin/busybox cat /proc/meminfo 2>>calls.log | sed 's/^/meminfo /'
  $K exec lean1 -- /bin/sh -c '/bin/busybox cat /proc/cmdline; /bin/busybox dmesg | /bin/busybox grep -iE "Memory:|reserved|crashkernel|swiotlb|hugepage"' 2>>calls.log | sed 's/^/guestlog /'
  $K stop lean1 --wait >>calls.log 2>&1
}
# L18: the lean VM for a part run on its own (memsamples).
part_ensure_lean() { $K inspect lean1 >/dev/null 2>&1 || $K create lean1 $LEAN --wait >>calls.log 2>&1; echo "result ensure.lean1 $?"; }
# Idle footprint: start NAME and print its run for the root sampler.
part_up() { $K start "$1" --wait --timeout 900; echo "result up.$1 $?"; echo "run $1 $(run_id "$1")"; }
part_down() { $K stop "$1" --wait --timeout 300; echo "result down.$1 $?"; }

# Blank disks: 20 creates of a 1 GiB and of an 8 GiB disk (the image is
# cached by then), each removed after.
part_disks() {
  for size in 1024 8192; do
    for i in $(seq 20); do
      timed disk.create.$size $K create d$size-$i --image "$IMAGE" --cpus 1 --memory 256 --disk $size --no-internet --wait
      $K rm d$size-$i --wait >/dev/null 2>&1
    done
  done
}

# L18 (#308): what a kernel experiment must keep working on a lean VM:
# exec (over vsock), the network (DNS through Koala's gateway, a TCP
# fetch), and file transfers both ways, byte for byte.
part_func() {
  local sum
  $K create func1 --image "$IMAGE" --cpus 1 --memory 256 --disk 1024 --wait >>calls.log 2>&1; echo "result func.create $?"
  if ! $K start func1 --wait --timeout 300 >>calls.log 2>&1; then
    echo "result func.start 1"
    # Why it didn't boot. (A kernel that doesn't boot is best diagnosed bare:
    # cloud-hypervisor --kernel ... --console tty, no disk; see L18.)
    $K inspect func1 2>&1 | sed 's/^/inspect /'
  else
    echo "result func.start 0"
  fi
  $K exec func1 -- /bin/sh -c true >>calls.log 2>&1; echo "result func.exec $?"
  $K exec func1 -- /bin/sh -c 'nslookup -timeout=2 -retry=1 example.com' >>calls.log 2>&1; echo "result func.dns $?"
  $K exec func1 -- /bin/sh -c 'wget -q -T 10 -O /dev/null http://example.com/' >>calls.log 2>&1; echo "result func.tcp $?"
  head -c 4194304 /dev/urandom >blob.in
  $K cp blob.in func1:/tmp/blob >>calls.log 2>&1; echo "result func.cp-in $?"
  # The busybox image has no applet links, only /bin/busybox and /bin/sh.
  sum=$($K exec func1 -- /bin/busybox sha256sum /tmp/blob 2>>calls.log | cut -d' ' -f1)
  [ "$sum" = "$(sha256sum <blob.in | cut -d' ' -f1)" ]; echo "result func.cp-guest-sum $?"
  $K cp func1:/tmp/blob blob.out >>calls.log 2>&1; echo "result func.cp-out $?"
  cmp -s blob.in blob.out; echo "result func.cp-same $?"
  $K stop func1 --wait >>calls.log 2>&1; $K rm func1 --wait >>calls.log 2>&1; echo "result func.rm $?"
}

# L18 E5: a trimmed full guest must still run a container: an image
# imported from the guest tools' busybox, run with no network.
part_funcfull() {
  $K start full1 --wait --timeout 900 >>calls.log 2>&1; echo "result funcfull.start $?"
  $K cp ~/busybox full1:/tmp/busybox >>calls.log 2>&1; echo "result funcfull.cp $?"
  $K exec full1 -- /bin/sh -c 'cd /tmp && chmod 755 busybox && tar -c busybox | docker import - l18/bb >/dev/null' >>calls.log 2>&1
  echo "result funcfull.import $?"
  $K exec full1 -- docker run --rm --network none l18/bb /busybox true >>calls.log 2>&1; echo "result funcfull.docker $?"
  $K exec full1 -- systemctl is-system-running 2>>calls.log | sed 's/^/systemstate /'
  # R05B3: the units the image masks are inactive.
  $K exec full1 -- systemd-run --wait --pipe --quiet /bin/sh -c 'for u in systemd-random-seed.service systemd-update-utmp.service systemd-timesyncd.service systemd-journal-flush.service e2scrub_reap.service modprobe@dm_mod.service modprobe@loop.service modprobe@drm.service modprobe@efi_pstore.service modprobe@configfs.service sys-kernel-debug.mount dev-hugepages.mount; do echo "$u $(systemctl is-enabled $u 2>/dev/null) $(systemctl is-active $u 2>/dev/null)"; done' 2>>calls.log | sed 's/^/unitstate /'
  # R05B2: the full guest's disks' readahead (128 with koala-init).
  $K exec full1 -- systemd-run --wait --pipe --quiet /bin/sh -c 'for b in /sys/block/vd*; do echo "$b read_ahead_kb=$(cat $b/queue/read_ahead_kb)"; done' 2>>calls.log | sed 's/^/fullreadahead /'
  $K stop full1 --wait --timeout 300 >>calls.log 2>&1; echo "result funcfull.stop $?"
}
# L18 E4: the guest drops its page cache (and says its boot disk's
# readahead and cache before and after).
part_dropcache() {
  $K exec "$1" -- /bin/sh -c 'echo readahead_kb $(/bin/busybox cat /sys/block/vda/queue/read_ahead_kb); /bin/busybox grep -E "^(Cached|MemFree):" /proc/meminfo; sync; echo 3 > /proc/sys/vm/drop_caches; echo drop $?; /bin/busybox grep -E "^(Cached|MemFree):" /proc/meminfo' 2>>calls.log | sed 's/^/dropcache /'
}
# L18 E4: the guest's balloon device and whether it was offered free-page
# reporting (feature bit 5, VIRTIO_BALLOON_F_REPORTING).
part_balloon() {
  $K start lean1 --wait --timeout 300 >>calls.log 2>&1
  $K exec lean1 -- /bin/sh -c 'for d in /sys/bus/virtio/devices/*; do echo "$d device=$(/bin/busybox cat $d/device) driver=$(/bin/busybox basename $(/bin/busybox readlink $d/driver) 2>/dev/null) features=$(/bin/busybox cat $d/features)"; done; for b in /sys/block/vd*; do echo "$b read_ahead_kb=$(/bin/busybox cat $b/queue/read_ahead_kb) optimal_io_size=$(/bin/busybox cat $b/queue/optimal_io_size) max_sectors_kb=$(/bin/busybox cat $b/queue/max_sectors_kb)"; done' 2>>calls.log | sed 's/^/balloon /'
  $K stop lean1 --wait >>calls.log 2>&1
}
# L18 E4: fill 200 MiB of the lean guest's memory (tmpfs) and free it.
part_fill() { $K exec "$1" -- /bin/sh -c 'mkdir -p /dev/shm && dd if=/dev/zero of=/dev/shm/l18 bs=1M count=200 2>/dev/null; rm -f /dev/shm/l18; sync' >>calls.log 2>&1; echo "result fill.$1 $?"; }

"part_$1" "${@:2}"
