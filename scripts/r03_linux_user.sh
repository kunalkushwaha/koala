#!/bin/bash
# R03 (#258): the parts of test-r03-linux.sh that run as the user, through
# the installed manager and the real CLI. Each prints tagged lines that
# validate_r03.py reads:
#   sample MEASURE MILLISECONDS [RUN]   one timed CLI call (RUN: its run ID)
#   result MEASURE EXIT [DETAIL]        a call's outcome, kept for the checks
#   run NAME RUN                        a VM's current run, for the sampler
#
#   r03_linux_user.sh setup | lean | full | up NAME | down NAME | disks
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
  return $rc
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
    timed full.stop $K stop full1 --wait --timeout 300
  done
}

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

"part_$1" "${@:2}"
