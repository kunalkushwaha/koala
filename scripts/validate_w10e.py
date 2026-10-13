#!/usr/bin/env python3
"""W10E validator, over test-w10b.sh evidence: validate_w10e.py EVIDENCE.
Both failed runs (one in the manager before Running, one in the guest) must
have their serial console, read with `koala logs VM --serial --run RUN`."""
import os
import sys

E = sys.argv[1]
checks = []


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


for vm, when in (("ghostuser", "a start that failed in the manager, before Running"),
                 ("nocommand", "a start the guest refused later")):
    code = read("cases", f"logs-serial-{vm}.exit").strip()
    text = read("cases", f"logs-serial-{vm}.out")
    booted = "Linux version" in text or "vminitd" in text
    checks.append((code == "0" and booted and "RETENTION_EXPIRED" not in text,
                   f"AC1 the serial log of {when} ({vm}) is captured: {len(text)} bytes",
                   f"exit={code} {read('cases', f'logs-serial-{vm}.err')[-200:]}"))

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
