#!/bin/bash
# C21 (#282): a full VM's boot that ends degraded starts unless Koala is
# involved, and then says why. On a KVM Linux host, through the installed,
# systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh), as the user with the real CLI:
#   1. a full VM starts and is ready;
#   2. a unit that isn't Koala's, made to fail at boot: the VM starts again,
#      Running, and its worker journaled the unit as guest-degraded;
#   3. koala-network.service made to fail at boot: the start fails
#      BOOT_FAILED, and `koala inspect` names the unit and why.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-c21-linux.sh   (LSH_BUILD_DIR, LSH_NET choose the build)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init c21-linux "" ""
lsh_start
lsh_setup

lsh_user '
  PIN=$(cat pin); K=payload/bin/koala
  $K system install --registry-leaf-sha256 $PIN
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  systemctl --user restart koala-manager.service
  for i in $(seq 100); do [ -S $XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  STATE=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"stateRoot\"])" "$CONFIG")/state.sqlite3
  events() {  # the current run'"'"'s worker events of a type, as JSON lines
    RUN=$($K inspect c21 --json | python3 -c "import json,sys; v=json.load(sys.stdin); print((v.get(\"vm\", v)).get(\"currentRunId\") or \"\")")
    python3 -c "import sqlite3,sys; d=sqlite3.connect(\"file:\"+sys.argv[1]+\"?mode=ro\", uri=True); [print(r[0]) for r in d.execute(\"SELECT metadata_json FROM worker_events WHERE run_id=? AND type=?\", (sys.argv[2], sys.argv[3]))]" "$STATE" "$RUN" "$1"
  }
  echo "== create and start"
  $K create c21 --catalog ubuntu-24.04 --cpus 2 --memory 1024 --disk 8192 --no-internet --wait --timeout 300
  $K start c21 --wait --timeout 900; echo "start1 exit $?"
  $K exec c21 -- systemctl is-system-running --wait; echo "ready1 exit $?"
  echo "== a unit that is not Koala'"'"'s fails at boot"
  # Through systemd-run: an execution keeps its own mounts, and these files
  # belong in the root systemd boots from.
  $K exec c21 -- systemd-run --wait --pipe --quiet /bin/sh -c "printf \"[Unit]\nDescription=C21 failing unit\n[Service]\nType=oneshot\nExecStart=/bin/false\n[Install]\nWantedBy=multi-user.target\n\" >/etc/systemd/system/c21-fail.service && systemctl enable c21-fail.service"; echo "unit exit $?"
  $K exec c21 -- systemd-run --wait --pipe --quiet /bin/sh -c "ls -l /etc/systemd/system/multi-user.target.wants/c21-fail.service; findmnt -n -o SOURCE,FSTYPE,OPTIONS /; sync"
  # A note, not a check: a file written just before the stop, without a sync.
  $K exec c21 -- systemd-run --wait --pipe --quiet /bin/sh -c "echo kept >/etc/c21-unsynced"
  $K stop c21 --wait --timeout 300
  $K start c21 --wait --timeout 900; echo "start2 exit $?"
  $K exec c21 -- systemd-run --wait --pipe --quiet /bin/sh -c "ls -l /etc/systemd/system/c21-fail.service; systemctl status c21-fail.service --no-pager | head -8; journalctl -b -u c21-fail.service -o cat --no-pager | tail -5"
  $K inspect c21 --json | python3 -c "import json,sys; v=json.load(sys.stdin); print(\"state2\", (v.get(\"vm\", v))[\"observedState\"])"
  $K exec c21 -- systemd-run --wait --pipe --quiet /bin/sh -c "printf \"unsynced %s\\n\" \"\$(cat /etc/c21-unsynced 2>/dev/null || echo lost)\""
  echo "guest2 $($K exec c21 -- systemctl is-system-running)"
  echo "degraded2 $(events guest-degraded)"
  echo "== koala-network.service fails at boot"
  $K exec c21 -- systemd-run --wait --pipe --quiet /bin/sh -c "mkdir -p /etc/systemd/system/koala-network.service.d && printf \"[Service]\nExecStartPre=/bin/false\n\" >/etc/systemd/system/koala-network.service.d/c21.conf && systemctl daemon-reload && sync"; echo "dropin exit $?"
  $K stop c21 --wait --timeout 300
  $K start c21 --wait --timeout 900; echo "start3 exit $?"
  echo "== inspect"
  $K inspect c21
  $K inspect c21 --json | python3 -c "import json,sys; v=json.load(sys.stdin); v=v.get(\"vm\", v); print(\"failure3\", json.dumps(v.get(\"lastFailure\")))"
  $K rm c21 --wait --timeout 300; echo "rm exit $?"
' >"$OUT/cli.log" 2>&1
lsh_collect

python3 -I - "$OUT" <<'PY' | tee "$OUT/validation.txt"
import json, os, re, sys
out = sys.argv[1]
log = open(os.path.join(out, "cli.log")).read()
def value(key):
    found = re.findall(rf"^{key} (.*)$", log, re.M)
    return found[-1] if found else None
checks = []
def check(ok, label, detail=""): checks.append((bool(ok), label, detail))
check(value("start1 exit") == "0" and value("ready1 exit") == "0", "a full VM starts and is ready")
check(value("unit exit") == "0" and value("dropin exit") == "0", "the failing unit and drop-in are written in the guest's root")
check(value("start2 exit") == "0" and value("state2") == "Running",
      "with a failed unit that isn't Koala's, the VM starts again, Running", f"{value('start2 exit')} {value('state2')}")
check(value("guest2") == "degraded", "the guest is in fact degraded", value("guest2") or "")
check("c21-fail.service" in (value("degraded2") or ""), "the worker journaled the failed unit (guest-degraded)",
      value("degraded2") or "")
check(value("start3 exit") not in (None, "0"), "with koala-network.service failing, the start fails", value("start3 exit") or "")
failure = json.loads(value("failure3") or "null") or {}
reason = failure.get("reason") or ""
check(failure.get("code") == "BOOT_FAILED", "its failure is BOOT_FAILED", json.dumps(failure))
check("koala-network.service failed (exit-code)" in reason and "status=1/FAILURE" in reason,
      "its reason names the unit and why", reason)
check(re.search(r"state\s+Failed: BOOT_FAILED \(Koala's guest unit koala-network\.service failed", log),
      "koala inspect prints the reason")
check(value("rm exit") == "0", "the VM is removed")
print(f"NOTE a file written without a sync just before a stop: {value('unsynced')}")
failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(("PASS " if ok else "FAIL ") + label + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT {len(checks) - len(failed)} passed, {len(failed)} failed")
PY
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
