#!/usr/bin/env python3
"""C09F1 validator: validate_c09f1.py EVIDENCE (see test-c09f1.sh)."""
import os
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


def case(name):
    return read("cases", f"{name}.exit").strip(), read("cases", f"{name}.out") + read("cases", f"{name}.err")


def works(label):
    internet, broker, execd = case(f"{label}-internet"), case(f"{label}-broker"), case(f"{label}-exec")
    return {
        "published": read("cases", f"{label}-published.txt").strip() == "ok",
        "internet": internet[0] == "0" and "Example Domain" in internet[1],
        "broker": broker[0] == "0" and "hello-from-upstream" in broker[1],
        "exec": execd[0] == "0" and "exec-ok" in execd[1],
    }


for vm in ("svc", "fixed"):
    check(case(f"create-{vm}")[0] == "0" and case(f"start-{vm}")[0] == "0", f"{vm} is created and starts",
          case(f"start-{vm}")[1][-300:])
before = works("before")
check(all(before.values()) and read("cases", "before-state-svc.txt").strip() == "Running",
      "before the crash: svc serves, fetches, reaches its broker and runs exec", str(before))
check(read("cases", "before-state-fixed.txt").strip() == "Running", "before the crash: fixed is Running")

pid_before, pid_after = read("manager-pid-before.txt").strip(), read("manager-pid-after.txt").strip()
check(pid_before and pid_after and pid_before != pid_after, "the manager was SIGKILLed and a new one runs",
      f"{pid_before} -> {pid_after}")
check(read("holder.txt").strip() == "held", "fixed's host port was held by another process during the restart")

seconds = read("recovery-seconds.txt").strip()
check(seconds != "never" and float(seconds or 99) <= 10,
      f"AC1 svc was Running and serving on its old port {seconds} s after `system start`", seconds)
after = works("after")
check(read("cases", "after-state-svc.txt").strip() == "Running", "AC1 svc is Running, not Degraded",
      read("cases", "after-state-svc.txt"))
check(read("cases", "after-port.txt").strip() == read("cases", "before-port.txt").strip() != "",
      "AC1 svc keeps its published host port",
      f"{read('cases', 'before-port.txt').strip()} -> {read('cases', 'after-port.txt').strip()}")
for key in ("published", "internet", "exec"):
    check(after[key], f"AC1 after the restart: {key} works", str(after))
check(after["broker"], "AC2 after the restart: the broker grant works in the same run", case("after-broker")[1][-200:])
check(read("cases", "after-state-fixed.txt").strip() == "Degraded",
      "AC3 fixed could not rebind its held port and is Degraded, as before C09F1",
      read("cases", "after-state-fixed.txt"))
log = read("launchd-manager.log")
check(log.count("network rebuilt for run") == 1, "the manager rebuilt exactly one run's network",
      str(log.count("network rebuilt for run")))
check("Degraded" in log and "network session lost" in log, "the manager logged fixed's lost session as Degraded")
check(read("helpers-before.txt").strip() == "2" and read("helpers-after.txt").strip() == "1",
      "helpers: two before; after, only svc's new one (the old ones exited with the manager)",
      f"{read('helpers-before.txt').strip()} -> {read('helpers-after.txt').strip()}")
for vm in ("svc", "fixed"):
    check(case(f"rm-{vm}")[0] == "0", f"{vm} is removed", case(f"rm-{vm}")[1][-200:])
check(read("workers-final.txt").strip() == "", "no worker remains")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
