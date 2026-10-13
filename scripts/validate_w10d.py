#!/usr/bin/env python3
"""W10D validator: validate_w10d.py EVIDENCE (see test-w10d.sh)."""
import json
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


def case_ok(name):
    return read("cases", f"{name}.exit").strip() == "0"


check(case_ok("create-svc") and case_ok("start-svc"), "the service VM is created and starts",
      read("cases", "start-svc.err")[:300])

lines = {}
for name in sorted(os.listdir(os.path.join(E, "stress"))):
    if name.endswith(".txt") and name not in ("started.txt", "ended.txt"):
        lines[name[:-4]] = [l for l in read("stress", name).splitlines() if l.strip()]
sequential = lines.get("sequential", [])
concurrent = [l for k, v in lines.items() if k.startswith("concurrent-") for l in v]
after = [l for k, v in lines.items() if k.startswith("after-start-") for l in v]
everything = sequential + concurrent + after


def good(line):
    return line.split(" ", 1)[0] == "0" and "ok" in line and "CONFLICT" not in line


check(len(sequential) == 200 and all(good(l) for l in sequential), "AC3 200 sequential execs all succeed",
      str([l for l in sequential if not good(l)][:3]))
check(len(concurrent) == 100 and all(good(l) for l in concurrent), "AC3 100 execs from four concurrent loops all succeed",
      str([l for l in concurrent if not good(l)][:3]))
check(len(after) == 30 and all(good(l) for l in after), "AC3 execs right after each restart succeed",
      str([l for l in after if not good(l)][:3]))

runs = []
for cycle in range(1, 11):
    try:
        runs.append(json.loads(read("cases", f"inspect-{cycle}.out")).get("currentRunId"))
    except ValueError:
        runs.append(None)
check(all(case_ok(f"stop-{c}") and case_ok(f"start-{c}") for c in range(1, 11)),
      "AC3 10 stop/start cycles all succeed, none retried",
      str([c for c in range(1, 11) if not (case_ok(f"stop-{c}") and case_ok(f"start-{c}"))]))
check(None not in runs and len(set(runs)) == 10, "each cycle is a real restart (10 distinct runs)", str(runs))

conflicts = [n for n in sorted(os.listdir(os.path.join(E, "cases"))) if "CONFLICT" in read("cases", n)]
conflicts += [k for k, v in lines.items() if any("CONFLICT" in l for l in v)]
check(not conflicts, "AC3 no CONFLICT or 409 anywhere", str(conflicts))
check(case_ok("stop-final") and case_ok("rm-svc"), "the VM stops and is removed")
check(read("workers-final.txt").strip() == "", "no worker remains")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])
seconds = int(read("stress", "ended.txt") or 0) - int(read("stress", "started.txt") or 0)
print(f"stress window: {seconds} s, {len(everything)} execs")

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
