#!/bin/bash
# C23 (#284): a full VM's `koala stop` keeps what the guest wrote without a
# sync. On a KVM Linux host, through the installed, systemd-managed manager
# in the whole-manager harness (linux_system_harness.sh), as the user with
# the real CLI: ROUNDS rounds of writing files in the guest without a sync
# and at once `koala stop` and `koala start`; every file must come back
# whole. The guest's systemd must not take itself for a container once
# Koala has started it (the image's /.dockerenv made it skip its shutdown
# sync). Each stop's worker events and console tail are kept.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-c23-linux.sh [ROUNDS]   (LSH_BUILD_DIR, LSH_NET choose the build;
#                                 C23_RUNTIME a runtime build directory)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
ROUNDS="${1:-3}"
lsh_init c23-linux "" "${C23_RUNTIME:-}"
lsh_start
lsh_setup

lsh_user '
  PIN=$(cat pin); K=payload/bin/koala
  $K system install --registry-leaf-sha256 $PIN
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  systemctl --user restart koala-manager.service
  for i in $(seq 100); do [ -S $XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  RUNTIME=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"runtimeRoot\"])" "$CONFIG")
  STATE=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"stateRoot\"])" "$CONFIG")/state.sqlite3
  run_id() { $K inspect c23 --json | python3 -c "import json,sys; v=json.load(sys.stdin); print((v.get(\"vm\", v)).get(\"currentRunId\") or \"\")"; }
  events() {  # a run'"'"'s worker events, one line each
    python3 -c "import sqlite3,sys; d=sqlite3.connect(\"file:\"+sys.argv[1]+\"?mode=ro\", uri=True); [print(\"event\", sys.argv[3], *r) for r in d.execute(\"SELECT received_at, type, metadata_json FROM worker_events WHERE run_id=? ORDER BY sequence\", (sys.argv[2],))]" "$STATE" "$1" "$2"
  }
  g() { $K exec c23 -- systemd-run --wait --pipe --quiet /bin/sh -c "$1"; }
  $K create c23 --catalog ubuntu-24.04 --cpus 2 --memory 1024 --disk 8192 --no-internet --wait --timeout 300
  $K start c23 --wait --timeout 900; echo "start0 exit $?"
  g "echo image \$(test -e /.dockerenv && echo dockerenv || echo clean); echo container0 \$(journalctl -b -o cat --no-pager | grep -m1 \"^Detected virtualization\"); echo systemd \$(systemctl --version | head -1)"
  for r in $(seq '"$ROUNDS"'); do
    echo "== round $r"
    # Without a sync: a line in /etc, and 4 MiB of known bytes in /var.
    g "mkdir -p /var/c23 && echo round-$r >/etc/c23-r$r && head -c 4194304 /dev/zero | tr \"\\\\0\" x >/var/c23/r$r"
    echo "written $r $(g "stat -c %s /etc/c23-r$r /var/c23/r$r | tr \"\\n\" \" \"")"
    echo "dirty $r $(g "grep ^Dirty: /proc/meminfo | tr -s \" \" | cut -d\" \" -f2")"
    RUN=$(run_id)
    # The run directory goes when the stop is confirmed (C18): keep its
    # console while the stop runs.
    DIR=$RUNTIME/$RUN
    mkdir -p keep/$r
    ( while :; do cp -f "$DIR"/serial.log keep/$r/ 2>/dev/null; sleep 0.05; done ) &
    COPY=$!
    $K stop c23 --wait --timeout 300; echo "stop$r exit $?"
    kill $COPY
    tail -n 4 keep/$r/serial.log | tr -d "\r" | sed "s/^/console $r /"
    events "$RUN" "$r"
    mkdir -p keep/start$r
    ( while :; do for f in "$RUNTIME"/*/serial.log; do cp -f "$f" keep/start$r/$(basename $(dirname "$f")).log 2>/dev/null; done; sleep 0.05; done ) &
    COPY=$!
    $K start c23 --wait --timeout 900; echo "start$r exit $?"
    kill $COPY
    if [ "$(tail -n1 /dev/null; $K inspect c23 --json | python3 -c "import json,sys; v=json.load(sys.stdin); print((v.get(\"vm\", v))[\"observedState\"])")" != Running ]; then
      for f in keep/start$r/*.log; do tr -d "\r" <"$f" | sed "s/\x1b\[[0-9;]*m//g" | tail -n 400 | sed "s/^/bootlog $r /"; done
      $K inspect c23 | sed "s/^/inspect $r /"
    fi
    echo "read $r $(g "cat /etc/c23-r$r; stat -c %s /var/c23/r$r; tr -d x </var/c23/r$r | wc -c" | tr "\n" " ")"
    echo "container$r $(g "systemd-detect-virt -c")"
    echo "dockerenv$r $(g "test -e /.dockerenv && echo present || echo absent")"
  done
  $K stop c23 --wait --timeout 300
  $K rm c23 --wait --timeout 300; echo "rm exit $?"
' >"$OUT/cli.log" 2>&1
lsh_collect

python3 -I - "$OUT" "$ROUNDS" <<'PY' | tee "$OUT/validation.txt"
import json, os, re, sys
out, rounds = sys.argv[1], int(sys.argv[2])
log = open(os.path.join(out, "cli.log")).read()
def value(key):
    found = re.findall(rf"^{key} (.*)$", log, re.M)
    return found[-1] if found else None
checks = []
def check(ok, label, detail=""): checks.append((bool(ok), label, detail))
check(value("start0 exit") == "0", "a full VM starts")
print(f"NOTE the image as booted: {value('image')}; systemd at the first boot: {value('container0')}; {value('systemd')}")
for r in range(1, rounds + 1):
    check((value(f"written {r}") or "").strip() == "8 4194304", f"round {r}: the guest wrote both files without a sync",
          value(f"written {r}") or "")
    print(f"NOTE round {r}: {value(f'dirty {r}')} kB unwritten in the guest when the stop began")
    check(value(f"stop{r} exit") == "0" and value(f"start{r} exit") == "0", f"round {r}: stop and start succeed")
    stopped = [json.loads(m.group(1)) for m in re.finditer(rf"^event {r} \S+ stopped (.*)$", log, re.M)]
    check(stopped and all(s.get("forced") == "false" for s in stopped),
          f"round {r}: the stop was graceful, not forced", json.dumps(stopped))
    check((value(f"read {r}") or "").strip() == f"round-{r} 4194304 0", f"round {r}: both files came back whole",
          value(f"read {r}") or "")
    check(value(f"container{r}") == "none" and value(f"dockerenv{r}") == "absent",
          f"round {r}: the guest is not a container (no /.dockerenv)",
          f"{value(f'container{r}')} {value(f'dockerenv{r}')}")
check(value("rm exit") == "0", "the VM is removed")
failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(("PASS " if ok else "FAIL ") + label + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT {len(checks) - len(failed)} passed, {len(failed)} failed")
PY
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
