#!/usr/bin/env python3
"""C21 (#285) and C23 (#290) on macOS: validates test-c21-c23-mac.sh's
evidence. One PASS/FAIL line per check, then a RESULT line."""
import json
import os
import re
import sys

E, ROUNDS = sys.argv[1], int(sys.argv[2])
passed = failed = 0


def check(cond, label, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS {label}")
    else:
        failed += 1
        print(f"FAIL {label}" + (f": {detail}" if detail else ""))


def read(*parts):
    path = os.path.join(E, *parts)
    return open(path, encoding="utf-8", errors="replace").read() if os.path.exists(path) else ""


def ok(name):
    return read("cli", name + ".exit").strip() == "0"


def why(name):
    return (read("cli", name + ".err") or read("cli", name + ".out"))[-300:]


def fields(text):
    return dict(re.findall(r"(\w+)=(\S*)", text))


def vm(name):
    try:
        body = json.loads(read("cli", name + ".out") or "{}")
    except json.JSONDecodeError:
        return {}
    return body.get("vm", body) if isinstance(body, dict) else {}


check(ok("create") and ok("start"), "a full VM (fixture-full) is created and starts", why("start"))

# 1. C23.
for n in range(1, ROUNDS + 1):
    got = fields(read("cli", f"read-{n}.out"))
    check(ok(f"write-{n}") and ok(f"stop-{n}") and ok(f"start-{n}") and got.get("etc") == f"round-{n}"
          and got.get("var_bytes") == "4194304" and got.get("var_x") == "0",
          f"C23 round {n}: files written without a sync come back whole after koala stop and start",
          str(got) + " " + why(f"start-{n}"))
guest = fields(read("cli", "container.out"))
check(guest.get("detect_virt_c") == "none" and guest.get("dockerenv") == "absent",
      "C23: after a restart the guest isn't a container to itself (systemd-detect-virt -c none, no /.dockerenv)",
      str(guest))

# 2. C21: a failing unit of the guest's own.
check(ok("unit") and ok("stop-unit") and ok("start-unit") and vm("state-unit").get("observedState") == "Running",
      "C21: with a failing unit of its own, the full VM starts and is Running",
      why("start-unit") + str(vm("state-unit").get("observedState")))
status = read("cli", "unit-status.out")
check("failed" in status, "C21: the unit did fail in the guest (systemctl is-failed)", status[-200:])

# 3. C21: koala-network.service fails at boot.
text = read("cli", "start-net.out") + read("cli", "start-net.err")
failure = vm("state-net").get("lastFailure") or {}
check(ok("dropin") and not ok("start-net") and "BOOT_FAILED" in text and failure.get("code") == "BOOT_FAILED",
      "C21: with koala-network.service failing, the start fails BOOT_FAILED", text[-300:] + json.dumps(failure)[:200])
inspect = read("cli", "inspect-net.out")
check("Koala's guest unit koala-network.service failed" in inspect,
      "C21: koala inspect says Koala's guest unit koala-network.service failed, and why",
      inspect[-400:])
check(ok("rm"), "the VM is removed")
check(not read("strays-after.txt").strip(), "no worker left running", read("strays-after.txt"))
print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed}/{passed + failed})")
sys.exit(1 if failed else 0)
