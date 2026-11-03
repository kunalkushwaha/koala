#!/bin/bash
# R03 (#258): performance and density on a KVM Linux host, through the
# installed, systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh), as the user with the real CLI, on a release
# build of Koala and a signed runtime release.
#
# Performance on one VM at a time: lean and full start and stop times,
# blank-disk creation, idle memory and Koala's memory per VM beyond its
# guest. No density on this host (the user, 2026-11-02: "not interested in
# density test on this laptop"). validate_r03.py checks the samples against
# docs/contracts/performance-budgets.json.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-r03-linux.sh   (LSH_BUILD_DIR: the release build, for example
#                        /build/r03/release; LSH_NET; R03_RELEASE a signed
#                        runtime release, R03_RUNTIME its runtime build;
#                        R03_PARTS some of: lean full idle disks, for a
#                        partial run that the validator then reports as
#                        incomplete; L18: "func", opt-in, checks a lean
#                        guest's exec, network and transfers; R03_PROBE=1 also records when
#                        each process of a start appears, r03_probe.py, for
#                        a diagnostic run, not a measurement)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
lsh_init r03-linux "${R03_RELEASE:-$ROOT_DIR/.artifacts/release-linux/0.1.0-linux-amd64.5}" \
  "${R03_RUNTIME:-$ROOT_DIR/.artifacts/runtime-linux/build-10}"
lsh_start
lsh_setup
LOG="$OUT/cli.log"

U() { lsh_user "bash /src/scripts/r03_linux_user.sh $*" >>"$LOG" 2>&1; }
M() { docker exec "$NAME" python3 -I /src/scripts/r03_memory.py "$@" >>"$LOG" 2>&1; }
# The host's state before a part: memory, swap, load, free disk, governor.
host() {
  docker exec -e PART="$1" "$NAME" bash -c '
    m() { awk -v k="$1:" "\$1==k {print \$2}" /proc/meminfo; }
    echo "host $PART memavailable_kib=$(m MemAvailable) swapused_kib=$(( $(m SwapTotal) - $(m SwapFree) )) load1=$(cut -d" " -f1 /proc/loadavg) diskfree_kib=$(df -k --output=avail /home/koala-test | tail -1 | tr -d " ") governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo none)"' >>"$LOG" 2>&1
}
runs() { grep -E "^run $1 " "$LOG" | tail -n 1 | awk '{print $2"="$3}'; }
# Idle footprint: one VM started, 60 s, its memory, stopped.
idle() {  # NAME GUEST_MIB
  U up "$1"; sleep 60
  M vm "$2" $(runs "$1")
  U down "$1"
}

docker exec "$NAME" bash -c 'cp /guest-tools/busybox /home/koala-test/busybox && chown koala-test /home/koala-test/busybox
  echo "machine cpu=$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | sed "s/^ //") cores=$(nproc) memtotal_kib=$(awk "/MemTotal/ {print \$2}" /proc/meminfo) kernel=$(uname -r)"
  echo "machine storage=$(df -T /home/koala-test | tail -1 | awk "{print \$2}") host_fs=$(findmnt -n -o FSTYPE --target /src 2>/dev/null)"
  echo "machine runtime=$(cat /home/koala-test/reference)"' >>"$LOG" 2>&1
echo "machine release=$(basename "$RELEASE") build=${LSH_BUILD_DIR:-/build/debug}" >>"$LOG"

PARTS=" ${R03_PARTS:-lean full idle disks} "
part() { [[ "$PARTS" == *" $1 "* ]]; }

U setup
host start; M manager
# L18: the probe polls /proc as root during the lean and full parts.
[ "${R03_PROBE:-0}" = 1 ] && docker exec -d "$NAME" python3 -I /src/scripts/r03_probe.py /tmp/probe.out /tmp/probe.stop
part lean && { host lean; U lean; }
part full && { host full; U full; }
if [ "${R03_PROBE:-0}" = 1 ]; then
  docker exec "$NAME" touch /tmp/probe.stop; sleep 1
  docker exec "$NAME" cat /tmp/probe.out >>"$LOG" 2>&1
  echo "probed" >>"$LOG"
fi
part idle && { host idle; part lean && idle lean1 256; part full && idle full1 1024; }
part disks && { host disks; U disks; }
part func && { host func; U func; }  # L18: opt-in, not in the default parts
part funcfull && { host funcfull; U funcfull; }  # L18 E5: opt-in, needs "full" first
part balloon && { host balloon; U ensure_lean; U balloon; }  # L18 E4: opt-in
part meminfo && { host meminfo; U ensure_lean; U meminfo; }  # L18: opt-in
if part memsamples; then  # L18: opt-in, needs "lean" first: three boots, memory at 30, 60, 120 s each
  host memsamples; U ensure_lean
  for r in 1 2 3; do
    U up lean1; prev=0
    for t in 30 60 120; do sleep $((t - prev)); prev=$t; M vm 256 "mem-r$r-${t}s=$(runs lean1 | cut -d= -f2)"; done
    U down lean1
  done
fi
if part fpr; then  # L18 E4: opt-in, needs "lean" first: memory before, after a fill, and as it settles
  host fpr; U up lean1; sleep 30; M vm 256 "fpr-idle=$(runs lean1 | cut -d= -f2)"
  U fill lean1; M vm 256 "fpr-0s=$(runs lean1 | cut -d= -f2)"
  for t in 5 15 30; do sleep $((t == 5 ? 5 : t == 15 ? 10 : 15)); M vm 256 "fpr-${t}s=$(runs lean1 | cut -d= -f2)"; done
  # Then the guest drops its page cache: is that memory given back too?
  U dropcache lean1; for t in 5 15; do sleep $((t == 5 ? 5 : 10)); M vm 256 "fpr-drop-${t}s=$(runs lean1 | cut -d= -f2)"; done
  U down lean1
fi
echo "parts$PARTS" >>"$LOG"
lsh_user 'payload/bin/koala rm lean1 --wait; payload/bin/koala rm full1 --wait' >>"$LOG" 2>&1
lsh_collect
# The CLI's own output, and the whole journal with its audit records (their
# recordedAt times give the start phases).
docker exec "$NAME" cat /home/koala-test/calls.log >"$OUT/calls.log" 2>&1
docker exec -u koala-test "$NAME" bash -c 'journalctl --user -u koala-manager.service --no-pager -o short-iso-precise' \
  >"$OUT/manager-journal-full.log" 2>&1

python3 -I "$ROOT_DIR/scripts/validate_r03.py" "$OUT" "$ROOT_DIR/docs/contracts/performance-budgets.json" \
  | tee "$OUT/validation.txt"
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
