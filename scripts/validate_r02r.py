#!/usr/bin/env python3
"""R02R validator (see test-r02r.sh).

  validate_r02r.py EVIDENCE"""
import json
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


def ok(name):
    return read("cases", f"{name}.exit").strip() == "0"


def load(name, default):
    try:
        return json.loads(read("cases", f"{name}.out"))
    except ValueError:
        return default


expected = read("expected-version.txt").strip()
check(ok("version") and read("cases", "version.out").strip() == f"koala {expected}",
      f"the archive's koala is {expected}", read("cases", "version.out").strip())
check(ok("install"), "system install --root succeeded", read("cases", "install.err")[-300:])
check(read("packaged-hermes.txt").strip() == "present", "the archive carries share/koala/vm-templates/hermes.json")

# W14: the listing, the plan and the help.
listed = load("template-list", {}).get("templates", []) if isinstance(load("template-list", {}), dict) else []
check(ok("template-list") and [(t.get("name"), t.get("version"), t.get("source")) for t in listed]
      == [("hermes", 1, "built-in")], "template list: hermes v1, built in", str(listed)[:300])
inspected = read("cases", "template-inspect.out")
check(ok("template-inspect") and inspected.startswith("hermes v1 (built in):")
      and "koala create hermes --template hermes makes:" in inspected,
      "template inspect hermes shows its parameters and plan", inspected[:300])
helptext = read("cases", "help-template-update.out")
check(ok("help-template-update") and "template update [--source URL]" in helptext,
      "help template update has its page", helptext[:300])

# W15, R02Q: the real tap, over https.
updated = read("cases", "template-update.out")
check(ok("template-update") and "updated the templates from https://raw.githubusercontent.com/kunalkushwaha/homebrew-koala/main/" in updated
      and "serial 1, signed by koala-release-1" in updated and updated.count(": same as built-in") == 7,
      "template update from the tap: serial 1, signed by koala-release-1, 7 the same as built-in",
      (updated + read("cases", "template-update.err"))[-400:])
after = read("cases", "template-list-after-update.out")
# W16 changed `template list` to tables; preview.9 printed `hermes v1: …`.
hermes_v1 = after.startswith("hermes v1:") or re.search(r"^hermes\s+v1\s", after, re.M) is not None
check(ok("template-list-after-update") and hermes_v1 and "(downloaded)" not in after,
      "after the update, hermes is still the built-in (same version)", after[:200])
# R02S: the user may have a cache of their own (they ran `template update`); it must be as it was.
check(read("user-cache-before.txt").strip() == read("user-cache-after.txt").strip() != "",
      "the user's own template cache is untouched (the same before and after)")

# W14: the plan without --yes and without a terminal; nothing is made.
plan = read("cases", "hermes-plan.err")
check(read("cases", "hermes-plan.exit").strip() == "1" and "Template hermes v1 (built in):" in plan
      and "It will make:" in plan and "no terminal to confirm on" in plan and "nothing was changed" in plan,
      "create --template hermes shows the plan, then refuses without --yes", plan[-500:])
vms = load("after-plan-list", None)
names = [v.get("name") for v in (vms if isinstance(vms, list) else (vms or {}).get("vms", []))] if vms is not None else None
check(ok("after-plan-list") and names is not None and "hermes" not in names, "no VM was made", str(vms)[:200])
volumes = read("cases", "after-plan-volumes.out")
check(ok("after-plan-volumes") and "hermes-data" not in volumes, "no volume was made", volumes[:200])
policies = read("cases", "after-plan-policies.out")
check(ok("after-plan-policies") and "hermes-openai" not in policies, "no policy was made", policies[:200])
credential = load("after-plan-credential", {})
check(not ok("after-plan-credential") or (isinstance(credential, dict) and credential.get("exists") is False),
      "no credential was stored", read("cases", "after-plan-credential.out")[:200] + read("cases", "after-plan-credential.err")[:200])

# W14: a whole template run on a real VM.
created = read("cases", "template-create.out") + read("cases", "template-create.err")
check(ok("template-create"), "create --template FILE --yes succeeded", created[-500:])
check("r02r is ready; its setup wrote /data/marker" in created, "the template's note is printed", created[-300:])
check("Template r02r-agent v1 (from the file" in created, "the plan names the template file", created[:300])
check(ok("marker") and read("cases", "marker.out").strip() == "hi from r02r",
      "the setup ran in the VM, with the parameter", read("cases", "marker.out")[:100] + read("cases", "marker.err")[:200])
try:
    labels = json.loads(read("cases", "inspect-created.out") or "{}").get("spec", {}).get("labels", {})
except ValueError:
    labels = {}
check(labels.get("koala.dev/template") == "r02r-agent" and labels.get("koala.dev/template-version") == "1"
      and labels.get("koala.dev/template-source") == "file", "the VM's labels name the template", str(labels))
again = read("cases", "create-again.err")
check(read("cases", "create-again.exit").strip() == "1" and "a VM named r02r exists" in again,
      "a second create with the same name refuses", again[-300:])

check(read("processes-after.txt").strip() == "", "no process from the test root remains", read("processes-after.txt")[:200])
check(all(ok(c) for c in ("rm", "volume-rm", "purge")), "the VM and volume were removed and the test root purged",
      read("cases", "purge.err")[-200:])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
