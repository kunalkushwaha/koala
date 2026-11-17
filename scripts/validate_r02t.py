#!/usr/bin/env python3
"""R02T validator (see test-r02t.sh).

  validate_r02t.py EVIDENCE"""
import json
import os
import sys

E = sys.argv[1]
checks = []

# The runtime a release installs, from scripts/fixtures/r02t-runtime-macos.json
# (updated with each Mac runtime, #492). R02T first checked preview.11's.
RUNTIME = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "r02t-runtime-macos.json")))
LEAN, FULL, CATALOG, KERNEL = RUNTIME["lean"], RUNTIME["full"], RUNTIME["catalog"], RUNTIME["kernel"]


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def ok(name):
    return read("cases", f"{name}.exit").strip() == "0"


def out(name):
    return read("cases", f"{name}.out").strip()


def both(name):
    return (read("cases", f"{name}.out") + read("cases", f"{name}.err"))[-400:]


expected = read("expected-version.txt").strip()
control = read("mode.txt").strip() == "--control"
try:
    configuration = json.loads(read("manager.json") or "{}")
except ValueError:
    configuration = {}

check(ok("version") and out("version") == f"koala {expected}", f"the archive's koala is {expected}", out("version"))
check(ok("install"), "system install --root succeeded", both("install"))
if not control:
    check(configuration.get("defaultRuntimeDigests", {}).get("lean") == LEAN,
          f"the lean runtime is {RUNTIME['runtime']}'s", str(configuration.get("defaultRuntimeDigests")))

if control:
    check(configuration.get("catalogDigests") == {} and configuration.get("runtimeDigestsByFamily") == {},
          "control: no catalog and no full runtime", str(configuration.get("catalogDigests")))
    check(not ok("full-create") and "IMAGE_INCOMPATIBLE" in both("full-create"),
          "control: a full VM from the catalog fails with IMAGE_INCOMPATIBLE", both("full-create"))
else:
    check(configuration.get("catalogDigests") == {"ubuntu-24.04": CATALOG},
          f"the catalog has ubuntu-24.04, {RUNTIME['runtime']}'s", str(configuration.get("catalogDigests")))
    check(configuration.get("runtimeDigestsByFamily") == {"ubuntu-24.04-full-v1": FULL},
          f"the full runtime is {RUNTIME['runtime']}'s", str(configuration.get("runtimeDigestsByFamily")))
    try:
        report = json.loads(out("install") or "{}")
    except ValueError:
        report = {}
    check(report.get("runtimePulled") is True, "the install pulled the runtime from the registry", out("install")[:300])

    check(ok("full-create"), "create --catalog ubuntu-24.04 succeeded", both("full-create"))
    check(ok("full-start"), "the full VM started", both("full-start"))
    check(ok("full-systemd") and out("full-systemd") == "running", "systemd is running", both("full-systemd"))
    check(ok("full-kernel") and (out("full-kernel") + "-").startswith(KERNEL + "-"), f"the kernel is {KERNEL}", both("full-kernel"))
    check(ok("full-docker") and out("full-docker") == "29.8.2", "Docker Engine 29.8.2 answers", both("full-docker"))
    check(ok("cp-in") and ok("cp-out") and read("cp-roundtrip.txt").strip() == "same",
          "koala cp copies a file in and back out unchanged", both("cp-in") + both("cp-out"))
    check(ok("full-stop") and ok("full-start-again"), "the full VM stopped and started again",
          both("full-stop") + both("full-start-again"))
    check(ok("full-kept") and out("full-kept") == read("marker-expected.txt").strip(),
          "the copied file was kept across the stop and start", both("full-kept"))
    inspected = read("cases", "full-inspect.out")
    check(ok("full-inspect") and FULL in inspected and LEAN not in inspected,
          "the VM runs on the full runtime", inspected[:300])
    check(ok("full-stop-again") and ok("full-rm"), "the full VM stopped and was removed",
          both("full-stop-again") + both("full-rm"))

check(ok("lean-job") and out("lean-job") == "aarch64", "a lean job still runs", both("lean-job"))
try:
    listed = json.loads(out("list-after") or "null")
except ValueError:
    listed = None
vms = listed.get("items") if isinstance(listed, dict) else None
check(ok("list-after") and vms == [], "no VM is left", out("list-after")[:200])
check(read("user-records-before.txt") == read("user-records-after.txt") != "",
      "the user's own cli-transfers folder is untouched")
check(read("processes-after.txt").strip() == "", "no process from the test root remains", read("processes-after.txt")[:200])
check(ok("purge"), "the test root was purged", both("purge"))

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
