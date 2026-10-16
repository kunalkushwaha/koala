#!/usr/bin/env python3
"""R02P validator (see test-r02p.sh).

  validate_r02p.py EVIDENCE"""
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


def ok(name):
    return read("cases", f"{name}.exit").strip() == "0"


expected = read("expected-version.txt").strip()
check(ok("version") and read("cases", "version.out").strip() == f"koala {expected}",
      f"the archive's koala is {expected}", read("cases", "version.out").strip())
check(ok("install"), "system install --root succeeded", read("cases", "install.err")[-300:])

# D08: the help and the template's description.
helptext = read("cases", "help-policy-create.out")
check(ok("help-policy-create") and "https://api.mistral.ai" in helptext and "groq" not in helptext.lower(),
      "help: --origin gives Mistral, and Groq is gone", helptext[-400:])
try:
    openai = next((t.get("description", "") for t in json.loads(read("cases", "policy-templates-json.out"))["templates"]
                   if t.get("name") == "openai"), "")
except (ValueError, KeyError, TypeError):
    openai = ""
check(ok("policy-templates") and ok("policy-templates-json") and "Mistral" in openai and "Groq" not in openai,
      "templates: openai's description names Mistral, not Groq", openai)

# S01F: the linked modules, from NOTICE.
notice = read("NOTICE")
check("github.com/containers/gvisor-tap-vsock v0.9.0" in notice
      and "gvisor.dev/gvisor v0.0.0-20260413194555-9680d69bf798" in notice,
      "NOTICE names gvisor-tap-vsock v0.9.0 and gVisor 20260413194555-9680d69bf798",
      [line for line in notice.splitlines() if "gvisor" in line])

# S01G: every connect succeeds, up to 128 at once.
runs = {}
for line in read("cases", "connects.out").splitlines():
    try:
        record = json.loads(line)
        runs[record["n"]] = record
    except (ValueError, KeyError):
        pass
check(all(ok(c) for c in ("create-net", "start-net", "connects")), "the VM ran the connects", read("cases", "connects.err")[-300:])
for n in (30, 64, 128):
    run = runs.get(n, {})
    check(run.get("results") == {"ok": n}, f"connects: {n} at once after UDP bursts all succeed", str(run))

check(read("processes-after.txt").strip() == "", "no process from the test root remains", read("processes-after.txt")[:200])
check(all(ok(c) for c in ("rm-net", "purge")), "the VM was removed and the test root purged", read("cases", "purge.err")[-200:])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
