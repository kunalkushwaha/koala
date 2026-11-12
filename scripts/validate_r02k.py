#!/usr/bin/env python3
"""R02K validator: validate_r02k.py EVIDENCE fixed|control (see test-r02k.sh)."""
import json
import os
import re
import sys

E, MODE = sys.argv[1], sys.argv[2]
checks = []
# The schema the build's embedded migrations end at: the newest
# Sources/KoalaCore/Resources/state-vN.sql (12 since C53), not a fixed number.
RESOURCES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "KoalaCore", "Resources")
SCHEMA = str(max(int(m.group(1)) for m in (re.fullmatch(r"state-v(\d+)\.sql", f) for f in os.listdir(RESOURCES)) if m))
CRASH = "could not load resource bundle"


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(name):
    try:
        return open(os.path.join(E, name), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def code(name):
    text = read(name).strip()
    return int(text) if text.lstrip("-").isdigit() else text


# The simulation: sandboxed processes can't see this checkout or reach launchd.
check(code("probe-checkout.exit") != 0 and "Operation not permitted" in read("probe-checkout.out"),
      "the checkout (and its build products) is unreadable inside the simulation", read("probe-checkout.out")[:200])
check(code("probe-launchctl.exit") != 0, "launchctl cannot run inside the simulation", read("probe-launchctl.out")[:200])
check(code("probe-plist.exit") != 0, "~/Library/LaunchAgents is unreadable inside the simulation")

install = read("install.out") + read("install.err")
manager_log = read("manager.out") + read("manager.err")
if MODE == "control":
    check(code("gate.exit") != 0 and "Koala_KoalaCore.bundle" in read("gate.out"),
          "AC3 the gate refuses the payload (names Koala_KoalaCore.bundle)", read("gate.out")[:300])
    check("pulling the runtime" in install and CRASH in install and code("install.exit") == 133,
          "AC1 `koala system install` dies with #3's fatal error (SIGTRAP, exit 133)",
          f"exit={read('install.exit').strip()} {install[-400:]}")
    check(CRASH in manager_log and code("manager.exit") == 133,
          "the installed koala-manager dies with the same error, SIGTRAP (the issue's workaround is not enough)",
          f"exit={read('manager.exit').strip()} {manager_log[-300:]}")
else:
    scanned = re.search(r"(\d+) Mach-O files name no resource bundle", read("gate.out"))
    # 5 in a payload without the broker (preview.5), 6 with it.
    check(code("gate.exit") == 0 and scanned and int(scanned.group(1)) >= 5,
          f"AC3 the gate passes: {scanned.group(1) if scanned else '?'} Mach-O files name no resource bundle",
          read("gate.out")[:300])
    check("Fatal error" not in install and CRASH not in install and code("install.exit") == 1,
          "AC2 `koala system install` does not crash", f"exit={read('install.exit').strip()} {install[-300:]}")
    check("pulling the runtime" in install and "LaunchAgents" in install,
          "AC2 the install pulls and imports the runtime, and stops only at the plist the sandbox denies",
          install[-400:])
    try:
        config = json.loads(read("manager.json"))
    except ValueError:
        config = {}
    check(config.get("runtimeTrustKeys") and config.get("defaultRuntimeDigests"),
          "AC2 the runtime import produced the manager's runtime configuration", str(sorted(config))[:200])
    check(read("state-user-version.txt").strip() == SCHEMA,
          f"AC2 the import created the state with the embedded migrations (schema {SCHEMA})", read("state-user-version.txt"))
    try:
        listed = json.loads(read("list.out"))
    except ValueError:
        listed = None
    check(code("list.exit") == 0 and isinstance(listed, (list, dict)),
          "AC2 the installed manager opens its state and answers `koala list`",
          f"exit={read('list.exit').strip()} {read('list.err')[:200]} {manager_log[-200:]}")
    check("Fatal error" not in manager_log and code("manager.exit") == 0,
          "AC2 the manager stops cleanly on SIGTERM", f"exit={read('manager.exit').strip()} {manager_log[-300:]}")
    check(read("state-user-version-after-manager.txt").strip() == SCHEMA, f"the manager keeps schema {SCHEMA}")

# AC5: the user's installation is untouched.
before, after = read("installation-before.txt"), read("installation-after.txt")
check(before and before == after, "AC5 the user's plist and launchd job are unchanged", f"{before!r} vs {after!r}")
check(read("default-root-changed.txt").strip() == "", "AC5 nothing in the default root changed",
      read("default-root-changed.txt")[:300])
check(read("leftover-processes.txt").strip() == "", "no process from the run is left", read("leftover-processes.txt")[:200])

failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(f"{'PASS' if ok else 'FAIL'} {label}" + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
