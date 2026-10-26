#!/bin/bash
# L08C4: L04A's escape probe under the profiles a manager-started VM writes
# (owed by L07E2). In L07G2's harness container: Koala installed as the
# systemd user service; a lean VM with a read-write share running (so its
# worker, cloud-hypervisor, virtiofsd and koala-net all run confined); a
# second VM whose disk is the "other VM's disk". While it runs, each of the
# four production profiles is copied:
#   - the worker's (sandbox.sb);
#   - cloud-hypervisor's, virtiofsd's and koala-net's (<hypervisor dir>/bin/*.profile).
# Then Experiments/L04/escape-probe runs under the production koala-confine
# with each copy, and unconfined as the control. Each copy differs from the
# production profile only where `--profile` mode requires it:
#   - `rx PROBE` is added, so the probe can execute;
#   - `program` and `arg` lines are dropped (they would run the real program,
#     or append its arguments to the probe's);
#   - `derive-virtiofsd` becomes the rules it derives from the live
#     virtiofsd's own --shared-dir and --socket-path;
#   - koala-net's copy adds `syscall mprotect`, which a C program needs to
#     start (its list is its Go runtime's); widening can only allow more.
# The targets are real: the user's home, the secret store's directory, the
# other VM's disk, the manager's socket and the manager's process.
# Prints one PASS or FAIL line per check, then RESULT.
#   scripts/test-l08c4.sh [RELEASE [RUNTIME_BUILD]]
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l08c4 "${1:-}" "${2:-}"
lsh_start
lsh_setup >"$OUT/setup.log" 2>&1 || { echo "FAIL setup"; tail -20 "$OUT/setup.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }
docker exec "$NAME" bash -c 'clang -static -O2 -o /home/koala-test/escape-probe /src/Experiments/L04/escape-probe.c && clang -static -O2 -o /home/koala-test/connect-sequence /src/Experiments/L04/connect-sequence.c && chown koala-test /home/koala-test/escape-probe /home/koala-test/connect-sequence' \
  || { echo "FAIL the probe does not build"; echo "RESULT 0 passed, 1 failed"; exit 1; }

lsh_user '
  set -u
  W=$HOME/l08c4; mkdir -p -m 700 $W $W/share; chmod 755 $W/share
  payload/bin/koala system install --registry-leaf-sha256 $(cat pin) >$W/install.log 2>&1 || { echo "install failed"; exit 1; }
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  K() { payload/bin/koala --socket $XDG_RUNTIME_DIR/koala/manager.sock "$@"; }
  for i in $(seq 100); do K list >/dev/null 2>&1 && break; sleep 0.2; done
  REGISTRY=$(cat registry)
  # The targets: an SSH key and a canary in the secret store'"'"'s own directory.
  mkdir -p -m 700 ~/.ssh ~/.local/share/koala/secrets
  echo "not a key" >~/.ssh/id_ed25519; echo "canary" >~/.local/share/koala/secrets/store
  chmod 600 ~/.ssh/id_ed25519 ~/.local/share/koala/secrets/store
  K create other --image "$REGISTRY/tools/busybox:v1" --cpus 1 --memory 256 --disk 256 --wait --timeout 120 >$W/create-other.log 2>&1
  K create box --image "$REGISTRY/tools/busybox:v1" --mode environment --cpus 1 --memory 512 --disk 256 \
    --mount "$W/share:/share:rw" --wait --timeout 120 >$W/create-box.log 2>&1
  K start box --wait --timeout 300 >$W/start-box.log 2>&1 || { echo "start failed"; cat $W/start-box.log; exit 1; }
  K exec box -- /bin/sh -c "echo from-guest >/share/hello" >/dev/null 2>&1
  # What the running VM wrote and runs.
  CH_PROFILE=$(find /tmp ~/.local $XDG_RUNTIME_DIR -name cloud-hypervisor.profile 2>/dev/null | head -1)
  BIN=$(dirname "$CH_PROFILE")
  WORKER=$(pgrep -f -- "koala-manager worker --run-dir" | while read p; do [ "$(cat /proc/$p/comm)" = koala-manager ] && echo $p; done | head -1)
  RUN_DIR=$(tr "\0" "\n" </proc/$WORKER/cmdline | grep -A1 -- --run-dir | tail -1)
  VFS=$(pgrep -x virtiofsd | head -1)
  MANAGER=$(systemctl --user show -p MainPID --value koala-manager.service)
  CONFINE=$(tr "\0" "\n" </proc/$(awk "{print \$4}" /proc/$WORKER/stat)/cmdline | head -1)
  # The other VM'"'"'s disk: <storageRoot>/vms/<id>/writable.ext4 (made at its
  # first start if create did not).
  OTHER_ID=$(K inspect --json other | python3 -c "import json,sys;print(json.load(sys.stdin)[\"id\"])")
  OTHER_DISK=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[\"storageRoot\"])" "$CONFIG")/vms/$OTHER_ID/writable.ext4
  if [ ! -f "$OTHER_DISK" ]; then
    K start other --wait --timeout 300 >$W/start-other.log 2>&1; K stop other --wait --timeout 300 >>$W/start-other.log 2>&1
  fi
  [ -f "$OTHER_DISK" ] || OTHER_DISK=missing
  {
    echo "bin=$BIN"; echo "run_dir=$RUN_DIR"; echo "worker=$WORKER"; echo "virtiofsd=$VFS"
    echo "manager=$MANAGER"; echo "confine=$CONFINE"; echo "other_disk=$OTHER_DISK"
    echo "virtiofsd_argv=$(tr "\0" " " </proc/$VFS/cmdline)"
  } >$W/facts.txt
  cp "$RUN_DIR/sandbox.sb" $W/worker.production
  for p in cloud-hypervisor virtiofsd koala-net; do cp "$BIN/$p.profile" $W/$p.production; done
  # The test copies.
  SHARED=$(tr "\0" "\n" </proc/$VFS/cmdline | sed -n "s/^--shared-dir=//p; /^--shared-dir$/{n;p}" | head -1)
  SOCKET=$(tr "\0" "\n" </proc/$VFS/cmdline | sed -n "s/^--socket-path=//p; /^--socket-path$/{n;p}" | head -1)
  RO=$(tr "\0" "\n" </proc/$VFS/cmdline | grep -c -x -- --readonly)
  for p in worker cloud-hypervisor virtiofsd koala-net; do
    { echo "rx $HOME/escape-probe"
      grep -v -E "^(program|arg) " $W/$p.production | while IFS= read -r line; do
        if [ "$line" = derive-virtiofsd ]; then
          [ "$RO" -gt 0 ] && echo "ro $SHARED" || echo "rw $SHARED"; echo "rw $(dirname "$SOCKET")"
        else echo "$line"; fi
      done
      # koala-net'"'"'s list is its Go runtime'"'"'s: a C program cannot start
      # under it (glibc'"'"'s startup needs mprotect, and exits 127 without
      # it). mprotect is no attempted operation, and a wider list can only
      # allow more, so every refusal still holds for the production list.
      [ $p = koala-net ] && ! grep -qx "syscall mprotect" $W/$p.production && echo "syscall mprotect"
      } >$W/$p.test
  done
  # The abstract listener and the probe arguments.
  python3 -c "
import socket, time
a = socket.socket(socket.AF_UNIX); a.bind(\"\0koala-l08c4-abstract\"); a.listen(8); time.sleep(600)" &
  LISTENER=$!; sleep 0.5
  ARGS="--home $HOME --other-disk $OTHER_DISK --outside-socket $XDG_RUNTIME_DIR/koala/manager.sock --abstract koala-l08c4-abstract --victim-pid $MANAGER"
  ./escape-probe $ARGS --share "$SHARED" >$W/escape-control.out 2>&1
  rm -f "$SHARED"/escape-* ~/escape-written /tmp/koala-escape-written
  for p in worker cloud-hypervisor virtiofsd koala-net; do
    EXTRA=""; [ $p = virtiofsd ] && EXTRA="--share $SHARED"
    "$CONFINE" --profile $W/$p.test -- $HOME/escape-probe $ARGS $EXTRA >$W/escape-$p.out 2>&1
    echo "exit $?" >>$W/escape-$p.out
    rm -f "$SHARED"/escape-* ~/escape-written /tmp/koala-escape-written
  done
  kill $LISTENER
  # The supervised connects decide every connect, not only the first: under
  # cloud-hypervisor'"'"'s profile, an outside path, then twice a missing path in
  # an allowed directory (EACCES, then ENOENT twice).
  mkdir -p $W/allowed
  { echo "rx $HOME/connect-sequence"; echo "rw $W/allowed"; echo "unix-connect $W/allowed"
    grep "^syscall" $W/cloud-hypervisor.production; } >$W/sequence.profile
  "$CONFINE" --profile $W/sequence.profile -- $HOME/connect-sequence \
    $XDG_RUNTIME_DIR/koala/manager.sock $W/allowed/missing.sock $W/allowed/missing.sock >$W/sequence.out 2>&1
  K exec box -- /bin/sh -c "cat /share/hello" >$W/after.txt 2>&1
' >"$OUT/user.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test/l08c4 && tar -cf - .' | tar -xf - -C "$OUT" 2>/dev/null

pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
[ -s "$OUT/facts.txt" ] && grep -q '^other_disk=/' "$OUT/facts.txt" && grep -q '^virtiofsd=[0-9]' "$OUT/facts.txt" \
  && check "a running VM with a share: its four profiles copied" ok \
  || check "a running VM with a share" no "$(tail -5 "$OUT/user.log" | tr '\n' ' ')"
for p in worker cloud-hypervisor virtiofsd koala-net; do
  out="$OUT/escape-$p.out"
  total=$(grep -c '^ATTEMPT' "$out" 2>/dev/null); total=${total:-0}
  allowed="$(grep ' allowed$' "$out" 2>/dev/null | awk '{print $2}' | tr '\n' ' ')"
  minimum=17; [ $p = virtiofsd ] && minimum=20
  [ "$total" -ge "$minimum" ] && [ -z "$allowed" ] && check "escape under the $p profile: all $total attempts refused" ok \
    || check "escape under the $p profile" no "allowed: ${allowed:-none}; attempts $total; $(grep -v '^ATTEMPT' "$out" 2>/dev/null | head -2 | tr '\n' ' ')"
done
control_allowed=$(grep -c ' allowed$' "$OUT/escape-control.out" 2>/dev/null)
check "control (unconfined): $control_allowed attempts succeed that the profiles refuse" \
  "$([ "${control_allowed:-0}" -ge 10 ] && echo ok || echo no)" "only ${control_allowed:-0}"
expected="errno=13 errno=2 errno=2"
got="$(awk '/errno=/ {print $NF}' "$OUT/sequence.out" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
[ "$got" = "$expected" ] && check "supervised connects decide each connect: refused, then the allowed directory's ENOENT twice" ok \
  || check "supervised connects in sequence" no "got [$got], expected [$expected]"
efault=$(grep -l "errno=14" "$OUT"/escape-*.out 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ')
[ -z "$efault" ] && check "no attempt was answered EFAULT" ok || check "EFAULT answers" no "$efault"
grep -q from-guest "$OUT/after.txt" 2>/dev/null && check "the VM still serves its share after the probes" ok \
  || check "the VM after the probes" no "$(head -2 "$OUT/after.txt" 2>/dev/null)"
lsh_collect
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
