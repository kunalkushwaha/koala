#!/usr/bin/env python3
"""C09F2 validator: validate_c09f2.py EVIDENCE (see test-c09f2.sh).
S02B4's sequence must leave no worker: a Degraded run survives a manager
SIGKILL, is recovered (C09F1 rebuilds its network), and `system stop
--stop-vms` stops it."""
import os
import re
import sys

E = sys.argv[1]
checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


steps = {}
for block in read("observations.txt").split("== ")[1:]:
    name = block.split()[0]
    steps[name] = {
        "state": (re.search(r"^state (\S+)", block, re.M) or [None, None])[1],
        "workers": (re.search(r"^workers: (.*)$", block, re.M) or [None, ""])[1].split(),
        "helpers": (re.search(r"^helpers: (.*)$", block, re.M) or [None, ""])[1].split(),
    }
started, killed, crashed = steps.get("started", {}), steps.get("helper-killed", {}), steps.get("manager-killed", {})
restarted, stopped = steps.get("restarted", {}), steps.get("system-stopped", {})
check(started.get("state") == "Running" and len(started.get("workers", [])) == 1 and len(started.get("helpers", [])) == 1,
      "the VM runs with one worker and one helper", str(started))
check(killed.get("state") == "Degraded" and not killed.get("helpers") and killed.get("workers") == started.get("workers"),
      "killing its helper degrades the run; the worker stays", str(killed))
check(crashed.get("workers") == started.get("workers"), "the worker survives the manager SIGKILL", str(crashed))
check(restarted.get("state") == "Running" and restarted.get("workers") == started.get("workers")
      and len(restarted.get("helpers", [])) == 1,
      "the restarted manager recovers the same run and rebuilds its network (C09F1)", str(restarted))
check(read("cases", "system-stop.exit").strip() == "0" and "manager stopped" in read("cases", "system-stop.out"),
      "`system stop --stop-vms` succeeds", read("cases", "system-stop.out")[-300:])
check(stopped.get("workers") == [] and stopped.get("helpers") == [],
      "no worker or helper is left after `system stop --stop-vms`", str(stopped))
check(steps.get("cleanup-start", {}).get("state") == "Stopped", "the VM is Stopped, not lost")
check(read("workers-final.txt").strip() == "", "no worker remains at the end")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
