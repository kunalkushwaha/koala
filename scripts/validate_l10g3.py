#!/usr/bin/env python3
"""L10G3: validates test-l10g3.sh's evidence. PASS/FAIL lines for the probe
itself; FINDING lines for what the host got (the answer to L13); RESULT."""
import os
import sys

E = sys.argv[1]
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


ok = lambda name: read("cli", name + ".exit").strip() == "0"
check(ok("create") and ok("start"), "the VM with a writable share is created and started", read("cli", "start.err")[-300:])
guest = read("cli", "guest.out")
check(ok("guest") and "uid=0" in guest, "the guest ran as root in the share", (guest + read("cli", "guest.err"))[-300:])
modes = {line.split()[0]: line.split()[1:] for line in read("host-modes.txt").splitlines() if "missing" not in line}
check(set(modes) == {"b4755", "b2755", "b6755", "chowned", "created6755"}, "the host sees every file the guest made",
      str(modes))
uid = read("host-uid.txt").strip()
for name, bits in (("b4755", "setuid"), ("b2755", "setgid"), ("b6755", "setuid and setgid"),
                   ("created6755", "created setuid and setgid")):
    if name in modes:
        print(f"FINDING {bits} file from the guest: host mode {modes[name][0]} ({modes[name][1]}), owner {modes[name][2]}")
if "chowned" in modes:
    print(f"FINDING chown to root from the guest: host owner {modes['chowned'][2]} (the user is {uid})")
check(ok("stop") and ok("rm"), "the VM stops and is removed")
check(not read("strays-after.txt").strip(), "no worker left running", read("strays-after.txt"))
print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed}/{passed + failed})")
sys.exit(1 if failed else 0)
