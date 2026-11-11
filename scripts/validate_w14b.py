#!/usr/bin/env python3
"""W14B: validate an evidence directory from scripts/test-w14b.sh.

One PASS or FAIL line per check, then a RESULT line. Exit 0 only if all pass.
"""
import json
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
cli = evidence / "cli"
results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))


def text(name):
    out = cli / f"{name}.out"
    err = cli / f"{name}.err"
    return (out.read_text() if out.exists() else "") + (err.read_text() if err.exists() else "")


def code(name):
    path = cli / f"{name}.exit"
    return int(path.read_text().strip()) if path.exists() else None


def lines(name):
    return text(name).splitlines()


def internet_of(name):
    """network.internet from `koala --json inspect VM`, wherever the spec sits."""
    try:
        document = json.loads((cli / f"{name}.out").read_text())
    except (OSError, ValueError):
        return None
    stack = [document]
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            network = node.get("network")
            if isinstance(network, dict) and isinstance(network.get("internet"), bool):
                return network["internet"]
            stack.extend(node.values())
        elif isinstance(node, list):
            stack.extend(node)
    return None


# The Mac's own internet, which the "on" probes need.
host = (evidence / "host-probe.txt").read_text().split()
check("host: this Mac reaches the probe host", host[-1] == "0" and host[0].startswith(("2", "3")), " ".join(host))

# Help.
help_lines = lines("help")
check("help: exit 0", code("help") == 0)
check("help: lists --internet",
      any(l.strip().startswith("--internet") and "With --template: give the VM internet access" in l for l in help_lines))
# An option's text may wrap onto the next line, under its own column.
help_text = " ".join(l.strip() for l in help_lines)
check("help: --no-internet works with --template",
      "--no-internet No internet access; grants still apply. Also with --template." in " ".join(help_text.split()),
      [l for l in help_lines if "internet" in l])
check("help: the example", any("koala create hermes --template hermes --internet" in l for l in help_lines))
wide = [l for l in help_lines if len(l) > 80]
check("help: every line within 80 columns (help's width)", not wide, repr(wide[:2]))

# Usage errors: refused before anything is sent, with the designed message.
for name, message in [
    ("refuse-both", "--internet and --no-internet exclude each other"),
    ("refuse-image", "--internet applies to create --template; other VMs have the internet unless --no-internet"),
    ("refuse-file", "--internet applies to create --template; other VMs have the internet unless --no-internet"),
    ("refuse-run", "--internet applies to create --template"),
    ("refuse-inspect", "--internet applies to create --template"),
]:
    check(f"{name}: refused ({message})", code(name) not in (0, None) and message in text(name),
          f"exit {code(name)}: {text(name).strip()[:200]}")

# The built-in hermes template: the plan with --internet, refused at the confirmation.
hermes = lines("hermes-plan")
check("hermes-plan: the plan says --internet changed the template's choice",
      "    internet on (--internet; the template has it off)" in hermes, "\n".join(hermes)[:600])
check("hermes-plan: the broker grant is unchanged", "    broker openai -> policy hermes-openai" in hermes)
check("hermes-plan: refused at the confirmation, nothing changed",
      code("hermes-plan") == 1 and any("no terminal to confirm on" in l and "nothing was changed" in l for l in hermes),
      f"exit {code('hermes-plan')}")
for name, key in [("list-after-hermes", None), ("policies-after-hermes", "policies"), ("volumes-after-hermes", "items")]:
    try:
        document = json.loads((cli / f"{name}.out").read_text())
        items = document if key is None and isinstance(document, list) else document.get(key or "items", document.get("vms", []))
        check(f"{name}: nothing was made", isinstance(items, list) and not items, str(document)[:200])
    except (OSError, ValueError) as error:
        check(f"{name}: nothing was made", False, str(error))

# The four creates.
cases = [
    ("closed-on", True, "    internet on (--internet; the template has it off)"),
    ("closed", False, "    internet off"),
    ("open-off", False, "    internet off (--no-internet; the template has it on)"),
    ("open", True, "    internet on"),
]
for vm, internet, line in cases:
    plan = lines(f"create-{vm}")
    check(f"{vm}: created", code(f"create-{vm}") == 0, f"exit {code(f'create-{vm}')}: {text(f'create-{vm}')[-300:]}")
    check(f"{vm}: the plan's line is exactly {line.strip()!r}", line in plan,
          repr([l for l in plan if "internet" in l]))
    check(f"{vm}: the VM's spec has internet {str(internet).lower()}", internet_of(f"inspect-{vm}") is internet,
          f"got {internet_of(f'inspect-{vm}')}")
    created = code(f"create-{vm}") == 0
    for probe in ("dns", "http"):
        status = code(f"probe-{probe}-{vm}")
        # A failure counts only from a VM that exists and ran the probe.
        ok = created and (status == 0 if internet else
                          status not in (0, None) and "NOT_FOUND" not in text(f"probe-{probe}-{vm}"))
        check(f"{vm}: {probe} to the internet {'works' if internet else 'fails'}", ok,
              f"exit {status}: {text(f'probe-{probe}-{vm}').strip()[:200]}")
    check(f"{vm}: stopped", code(f"stop-{vm}") == 0)

# No worker of this run is left.
strays = (evidence / "strays-after.txt").read_text() if (evidence / "strays-after.txt").exists() else ""
check("no worker of this run is left", "koala-w14b-" not in strays, strays[:200])

passed = sum(results)
print(f"RESULT: {'PASS' if passed == len(results) else 'FAIL'} ({passed}/{len(results)})")
sys.exit(0 if passed == len(results) else 1)
