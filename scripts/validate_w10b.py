#!/usr/bin/env python3
"""W10B validator: validate_w10b.py EVIDENCE (see test-w10b.sh)."""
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


def case(name):
    return read("cases", f"{name}.exit").strip(), read("cases", f"{name}.out") + read("cases", f"{name}.err")


def inspect(vm):
    try:
        return json.loads(read("cases", f"inspect-{vm}.out"))
    except ValueError:
        return {}


USER = 'the image has no user or group matching "ghost" in its /etc/passwd or /etc/group'
ERRNO = "no such file or directory (errno 2)"

# AC1: an unresolvable user.
code, text = case("start-ghostuser")
check(code != "0" and f"EXEC_START_FAILED: {USER}" in text,
      "AC1 `koala start --wait` prints EXEC_START_FAILED with the user named", text[-300:])
failure = inspect("ghostuser").get("lastFailure") or {}
check(inspect("ghostuser").get("observedState") == "Failed" and failure.get("code") == "EXEC_START_FAILED"
      and failure.get("reason") == USER and failure.get("operationId"),
      "AC1 `koala inspect` shows lastFailure with the code and the reason", str(failure))

start_op = next((l.split()[1] for l in read("cases", "start-ghostuser.out").splitlines() if l.startswith("failed ")), None)
check(start_op and (inspect("ghostuser").get("lastFailure") or {}).get("operationId") == start_op,
      "AC1 lastFailure names the user's own start operation", f"{start_op} vs {inspect('ghostuser').get('lastFailure')}")

# AC2: a program that does not exist: the guest's errno.
code, text = case("start-nocommand")
failure = inspect("nocommand").get("lastFailure") or {}
check(inspect("nocommand").get("observedState") == "Failed" and failure.get("code") == "EXEC_START_FAILED"
      and ERRNO in (failure.get("reason") or ""),
      "AC2 a missing program fails with the guest's errno text", f"start: {text[-200:]} lastFailure: {failure}")
check(code == "0" or ERRNO in text, "AC2 if the start itself failed, it printed the errno text", text[-200:])

# AC3: exec names the user.
code, text = case("exec-ghost")
check(code != "0" and "INVALID_ARGUMENT" in text and '"ghost"' in text and "should-not-run" not in text,
      "AC3 `exec --user ghost` is refused with INVALID_ARGUMENT and names the user", text[-300:])

# Control: a VM that starts has no lastFailure, and exec works.
code, text = case("start-ok")
check(code == "0" and text.strip().splitlines()[0].startswith("succeeded") and ":" not in text.strip().splitlines()[0],
      "control: a good start prints `succeeded OP` with no reason", text[-200:])
check(inspect("ok").get("observedState") == "Running" and "lastFailure" not in inspect("ok"),
      "control: a running VM has no lastFailure")
check(case("exec-ok")[0] == "0" and "ran" in case("exec-ok")[1], "control: exec works")

# AC5: the serial-log finding is recorded, with whatever the run reported.
for vm in ("ghostuser", "nocommand"):
    check(read("cases", f"run-id-{vm}.txt").strip() != "", f"AC5 the failed {vm} run is identified from events")
for name in ("stop-ok", "rm-ghostuser", "rm-nocommand", "rm-ok"):
    check(case(name)[0] == "0", f"{name} succeeded", case(name)[1][-200:])
check(read("workers-final.txt").strip() == "", "no worker remains")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])

for vm in ("ghostuser", "nocommand"):
    code, text = case(f"logs-serial-{vm}")
    print(f"serial log of the failed {vm} run: exit={code} {text.strip()[-160:]!r}")
failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
