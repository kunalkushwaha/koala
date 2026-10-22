#!/bin/bash
# L08B: reproduces W09A2B's intermittent hang. `koala cp` onto an existing
# guest file without --replace sometimes never ends: the guest agent waits
# for its first frame. Loops the suite's single-file and single-exists pair
# against one lean VM in L07G2's harness. Any copy still running after 20 s
# is a hang; the script then records the CLI's, manager's and worker's
# threads and sockets before it stops.
#   [TRACE=1] scripts/repro-l08b-copy-hang.sh [ITERATIONS [pair|suite]]
# pair: only the two copies; suite: first the suite's earlier copies (a tree
# in, the tree back out, a one-file directory), each iteration.
set -uo pipefail
ITERATIONS="${1:-60}"; MODE="${2:-suite}"; TRACE="${TRACE:-0}"
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l08b-copy-hang
lsh_start
lsh_setup >"$OUT/setup.log" 2>&1 || { echo "FAIL setup"; cat "$OUT/setup.log"; exit 1; }
docker exec "$NAME" bash -c 'apt-get install -y -qq strace iproute2 >/dev/null 2>&1' || true

lsh_user "
  set -u
  MODE=$MODE
  PIN=\$(cat pin)
  payload/bin/koala system install --registry-leaf-sha256 \$PIN >install.log 2>&1 || { echo 'FAIL install'; exit 1; }
  CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)' \"\$CONFIG\" \"\$PIN\"
  systemctl --user restart koala-manager.service
  for i in \$(seq 100); do [ -S \$XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  K() { payload/bin/koala --socket \$XDG_RUNTIME_DIR/koala/manager.sock \"\$@\"; }
  REGISTRY=\$(cat registry)
  mkdir -p h/tree/sub h/one; printf one >h/a.txt; printf two >h/b.txt; chmod 0640 h/a.txt
  # W09A2B's tree: an 8 MiB file (more than the manager's 4 MiB credit
  # window), a symlink, modes; and its one-file directory.
  head -c 8388608 /dev/urandom >h/tree/big.bin; printf x >h/tree/sub/u.txt; : >h/tree/empty
  ln -s ../empty h/tree/sub/link; printf first >h/one/a.txt
  K create web --image \"\$REGISTRY/tools/busybox:v1\" --mode environment --cpus 2 --memory 1024 --disk 1024 --wait --timeout 120 >/dev/null || { echo 'FAIL create'; exit 1; }
  K start web --wait --timeout 300 >/dev/null || { echo 'FAIL start'; exit 1; }
  K exec web -- /bin/sh -c 'mkdir -p /tmp' >/dev/null 2>&1
  # One copy, in the background; still running after LIMIT s is a hang,
  # which stays as it is (90 s) while the host records it.
  copy() {
    local name=\$1 limit=\$2; shift 2
    # The CLI's socket traffic, kept for a hang (TRACE=1).
    if [ $TRACE = 1 ]; then
      strace -f -qq -tt -s 200 -e trace=connect,read,write,writev,sendmsg,recvmsg,close -o cp-\$i-\$name.strace \
        payload/bin/koala --socket \$XDG_RUNTIME_DIR/koala/manager.sock cp \"\$@\" >cp-\$i-\$name.log 2>&1 &
    else
      payload/bin/koala --socket \$XDG_RUNTIME_DIR/koala/manager.sock cp \"\$@\" >cp-\$i-\$name.log 2>&1 &
    fi
    local pid=\$!
    for t in \$(seq \$((limit * 10))); do kill -0 \$pid 2>/dev/null || break; sleep 0.1; done
    if kill -0 \$pid 2>/dev/null; then
      echo \"FAIL iteration \$i: cp \$* (\$name) is still running after \$limit s\"
      echo \$pid >hung.pid; sleep 90; exit 1
    fi
    wait \$pid
  }
  passed=0
  for i in \$(seq $ITERATIONS); do
    K exec web -- /bin/sh -c 'rm -rf /tmp/a.txt /tmp/t /tmp/one' >/dev/null 2>&1; rm -rf h/back
    if [ \"\$MODE\" = suite ]; then  # the suite's copies before single-exists
      copy tree-to 60 h/tree web:/tmp/t || { echo \"FAIL iteration \$i: tree-to\"; exit 1; }
      copy tree-from 60 web:/tmp/t h/back || { echo \"FAIL iteration \$i: tree-from\"; exit 1; }
      copy one-to 20 h/one web:/tmp/one || { echo \"FAIL iteration \$i: one-to\"; exit 1; }
    fi
    copy single 20 h/a.txt web:/tmp/a.txt; single=\$?
    K exec web -- /bin/sh -c 'cat /tmp/a.txt' >/dev/null 2>&1
    copy exists 20 h/b.txt web:/tmp/a.txt; exists=\$?
    if [ \$single -ne 0 ] || [ \$exists -eq 0 ]; then
      echo \"FAIL iteration \$i: single-file exit \$single, single-exists exit \$exists\"; exit 1
    fi
    passed=\$((passed + 1))
  done
  echo \"PASS \$passed iterations: each copy onto an existing file was refused promptly\"
" >"$OUT/loop.log" 2>&1 &
LOOP=$!
while kill -0 $LOOP 2>/dev/null && ! docker exec "$NAME" test -f /home/koala-test/hung.pid; do sleep 2; done
cat "$OUT/loop.log"
if docker exec "$NAME" test -f /home/koala-test/hung.pid; then
  # The hang, as it stands: every Koala thread's wait and every socket's queue.
  docker exec "$NAME" bash -c '
    CP=$(cat /home/koala-test/hung.pid)
    echo "== processes"; ps -eo pid,ppid,etime,args | grep -E "koala|cloud-hyp" | grep -v grep | cut -c1-200
    for p in $CP $(pgrep -f "koala-manager --config") $(pgrep -f "koala-manager worker"); do
      echo "== threads of $p"
      for t in /proc/$p/task/*; do echo "$(cat $t/wchan) $(cut -d" " -f1 $t/syscall)"; done | sort | uniq -c
    done
    echo "== sockets with queued bytes"; ss -xap | awk "NR==1 || \$3>0 || \$4>0" | cut -c1-200
    echo "== CLI for 5 s"; timeout 5 strace -f -tt -p $CP 2>&1 | grep -vE "futex|epoll_wait|timerfd|<unfinished|resumed>" | head -40
  ' >"$OUT/hang.txt" 2>&1
  docker exec "$NAME" bash -c 'cd /home/koala-test && tail -n +1 cp-*-exists.log | tail -20' >>"$OUT/hang.txt" 2>&1
  docker exec "$NAME" bash -c 'cd /home/koala-test; tar -cf - cp-*.strace 2>/dev/null' | tar -xf - -C "$OUT" 2>/dev/null
  echo "hang state: $OUT/hang.txt"
fi
wait $LOOP
lsh_collect
grep -q "^PASS" "$OUT/loop.log" && echo "RESULT 1 passed, 0 failed" || { echo "RESULT 0 passed, 1 failed"; exit 1; }
