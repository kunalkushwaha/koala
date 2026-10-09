#!/usr/bin/env python3
"""Checks over R02J evidence: preview.3 -> preview.4 over a running networked
VM, with C06A's sandboxed helper after the upgrade.
Usage: validate_r02j.py EVIDENCE_DIR"""
import sys
from pathlib import Path

E = Path(sys.argv[1])
cases = E / "cases"
count = 0


def text(path):
    return path.read_text(errors="replace").strip() if path.exists() else ""


def case(name):
    return text(cases / f"{name}.exit"), text(cases / f"{name}.out") + text(cases / f"{name}.err")


def require(ok, message):
    global count
    count += 1
    if not ok:
        raise SystemExit(f"R02J validation failed: {message}")


# Versions.
require("0.1.0-preview.3" in case("old-version")[1], f"OLD is preview.3: {case('old-version')[1]!r}")
require("0.1.0-preview.4" in case("new-version")[1], f"NEW is preview.4: {case('new-version')[1]!r}")

# preview.3 baseline: a networked VM serves and fetches.
for name in ["old-install", "old-volume", "old-create", "old-start"]:
    require(case(name)[0] == "0", f"{name} succeeded: {case(name)[1][-200:]!r}")
require(text(cases / "old-ok.txt") == "fetched", f"under preview.3 the VM fetched from the internet: {text(cases / 'old-ok.txt')!r}")
require(text(cases / "old-page.txt") != "", "under preview.3 the published page served")

# The upgrade: refused while the VM runs, then accepted with --stop-vms.
require(case("new-install-refused")[0] not in ("", "0"), f"the upgrade is refused while a VM runs: {case('new-install-refused')[1][-200:]!r}")
require(case("new-install")[0] == "0", f"the upgrade with --stop-vms succeeded: {case('new-install')[1][-300:]!r}")
require("0.1.0-preview.4" in case("new-info")[1], f"system info reports preview.4: {case('new-info')[1][-200:]!r}")
require("r02j-keep" in case("new-volumes")[1], "the volume survived the upgrade")
old_pid, new_pid = text(E / "pid-old.txt"), text(E / "pid-new.txt")
require(old_pid and new_pid and old_pid != new_pid, f"a new manager runs after the upgrade: {old_pid} -> {new_pid}")

# C06A carried over: the config names the new sandboxed bundle.
new_helper = text(E / "new-helper.txt")
require("KoalaNet.app" in new_helper and "0.1.0-preview.4" in new_helper,
        f"manager.json names preview.4's KoalaNet.app: {new_helper!r} (was {text(E / 'old-helper.txt')!r})")

# The VM under preview.4: restarts, serves, fetches, behind a sandboxed helper.
require(case("new-start")[0] == "0", f"the VM started under preview.4: {case('new-start')[1][-300:]!r}")
require(text(cases / "new-ok.txt") == "fetched", f"under preview.4 the VM fetched from the internet: {text(cases / 'new-ok.txt')!r}")
require(text(cases / "new-page.txt") != "", "under preview.4 the published page served")
require(text(E / "helper-sandboxed.txt") == "1", f"the VM's helper is App-Sandboxed: {text(E / 'helper-sandboxed.txt')!r}")
require(text(E / "manager-sandboxed.txt") == "0", f"control: the manager is not sandboxed: {text(E / 'manager-sandboxed.txt')!r}")

# R02G's check, and a clean end.
require(text(cases / "deep.status") == "400", f"deep JSON is refused with 400: {text(cases / 'deep.status')!r}")
require(text(E / "pid-after.txt") == new_pid, "the manager stayed up after the deep body")
for name in ["stop", "rm", "new-volume-rm", "uninstall"]:
    require(case(name)[0] == "0", f"{name} succeeded: {case(name)[1][-200:]!r}")
require(text(E / "managers-final.txt") == "" and text(E / "helpers-final.txt") == "",
        "no manager or helper remains after the purge")
print(f"R02J validation passed: {count} checks")
