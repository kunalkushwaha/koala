#!/usr/bin/env python3
"""W10A validator: validate_w10a.py EVIDENCE (see test-w10a.sh)."""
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


def guest(name):
    return read("guest", f"{name}.out").strip()


def ok(name):
    return read("guest", f"{name}.exit").strip() == "0"


def case_ok(name):
    return read("cases", f"{name}.exit").strip() == "0"


for vm in ("rootvm", "usersvm", "plainvm"):
    check(case_ok(f"create-{vm}") and case_ok(f"start-{vm}"), f"{vm} is created and starts",
          read("cases", f"start-{vm}.err")[:300] + read("cases", f"start-{vm}.out")[:200])

# AC1: User root, no "user" in the spec.
check(guest("primary-rootvm") == "uid=0 gid=0 HOME=/root", "AC1 an image with User root starts; its primary runs as 0:0 with HOME=/root",
      guest("primary-rootvm"))
check(ok("root-default") and guest("root-default") == "uid=0 gid=0 HOME=/root", "AC1 exec in that VM runs as root with HOME=/root",
      guest("root-default"))
# AC2: a named non-root user from a second layer.
check(guest("primary-usersvm") == "uid=1000 gid=1000 HOME=/home/app",
      "AC2 an image with User app starts; its primary runs as 1000:1000 with HOME=/home/app", guest("primary-usersvm"))
expected = {
    "users-default": "uid=1000 gid=1000 HOME=/home/app",
    "users-app-staff": "uid=1000 gid=50 HOME=/home/app",
    "users-app-app": "uid=1000 gid=1000 HOME=/home/app",
    "users-uid": "uid=1000 gid=0 HOME=/home/app",
    "users-uid-group": "uid=1000 gid=50 HOME=/home/app",
    "users-root": "uid=0 gid=0 HOME=/root",
}
for name, want in expected.items():
    check(ok(name) and guest(name) == want, f"AC2/AC3 exec {name}: {want}", guest(name) + read("guest", f"{name}.err")[:200])
# AC3: an explicit HOME wins.
check(ok("users-home") and guest("users-home") == "uid=1000 gid=1000 HOME=/x", "AC3 an explicit --env HOME wins",
      guest("users-home"))
# AC4: unknown names fail closed with the same code as before.
for name in ("users-ghost", "users-ghost-group"):
    err = read("guest", f"{name}.err")
    check(not ok(name) and "INVALID_ARGUMENT" in err and "uid=" not in guest(name),
          f"AC4 {name} is refused with INVALID_ARGUMENT", err[:200])
# Control: an image without a user, and numeric IDs, as before (plus HOME).
check(guest("primary-plainvm") == "uid=0 gid=0 HOME=/root", "control: no user is root, now with HOME=/root",
      guest("primary-plainvm"))
check(ok("plain-numeric") and guest("plain-numeric") == "uid=42 gid=43 HOME=/", "AC6 numeric 42:43 is unchanged (HOME=/)",
      guest("plain-numeric"))
# AC5 / AC6: the sandboxed extractor recorded the users with the new builder.
records = []
for line in read("key-records.jsonl").replace("}{", "}\n{").splitlines():
    try:
        records.append(json.loads(line))
    except ValueError:
        pass
check(records and all(r.get("builderVersion", "").endswith("+koala-w10a.1") for r in records),
      "AC6 every prepared image is from the new builder (koala-w10a.1)", str([r.get("builderVersion") for r in records]))
passwds = [(r.get("users") or {}).get("passwd") or "" for r in records]
check(any("app:x:1000:1000:App:/home/app:/bin/sh" in p for p in passwds)
      and any(((r.get("users") or {}).get("group") or "").find("staff:x:50:app") >= 0 for r in records),
      "AC5 the sandboxed extractor reported the second layer's passwd and group", str(passwds)[:300])
check(read("key-count-1.txt").strip() == read("key-count-2.txt").strip() == "3",
      "AC6 a restart reuses the prepared image (3 key records before and after)",
      f"{read('key-count-1.txt').strip()} / {read('key-count-2.txt').strip()}")
def run_id(name):
    try:
        return json.loads(read("cases", f"{name}.out")).get("currentRunId")
    except ValueError:
        return None
check(case_ok("stop-usersvm") and case_ok("start-usersvm-2") and run_id("inspect-usersvm-1")
      and run_id("inspect-usersvm-2") and run_id("inspect-usersvm-1") != run_id("inspect-usersvm-2")
      and guest("primary-usersvm-2") == "uid=1000 gid=1000 HOME=/home/app",
      "a real restart (a new run) runs the primary as app again",
      f"{run_id('inspect-usersvm-1')} -> {run_id('inspect-usersvm-2')}: {guest('primary-usersvm-2')}")
for vm in ("rootvm", "usersvm", "plainvm"):
    check(case_ok(f"rm-{vm}"), f"{vm} is removed")
conflicts = [n for d in ("cases", "guest") for n in sorted(os.listdir(os.path.join(E, d)))
             if "CONFLICT" in read(d, n)]
check(not conflicts, "no CONFLICT or 409 anywhere (W10D; nothing is retried)", str(conflicts)[:300])
check(read("workers-final.txt").strip() == "", "no worker remains")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
