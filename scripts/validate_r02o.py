#!/usr/bin/env python3
"""R02O validator (see test-r02o.sh).

  validate_r02o.py EVIDENCE"""
import ast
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

try:
    names = sorted(t["name"] for t in json.loads(read("cases", "policy-templates.out"))["templates"])
except (ValueError, KeyError, TypeError):
    names = []
check(names == ["anthropic", "discord", "github", "openai", "slack", "telegram"],
      "templates: the six built-in templates are listed", str(names))

marks = read("cases", "marks.out").split()
seconds = float(read("cases", "stop-trapper.seconds") or 999)
state = json.loads(read("cases", "inspect-trapper.out") or "{}").get("observedState")
check(all(ok(c) for c in ("volume", "create-trapper", "start-trapper", "stop-trapper", "restart-trapper", "marks")),
      "stop: the trapper VM was created, started, stopped and started again")
check(marks[:3] == ["started", "term", "clean"],
      "stop: koala stop sent SIGTERM, and the command finished its cleanup", str(marks))
check(2.0 <= seconds < 8.0, f"stop: it took {seconds:.1f} s (the 2 s cleanup, not the 10 s limit)")
check(state == "Stopped", "stop: the VM ended Stopped", str(state))


def counts(prefix):
    for line in read("cases", "burst.out").splitlines():
        if line.startswith(prefix + " "):
            try:
                return ast.literal_eval(line[len(prefix) + 1:])
            except (ValueError, SyntaxError):
                return {}
    return {}


before, after = counts("before"), counts("after")
check(ok("create-net") and ok("start-net") and ok("burst"), "network: the VM ran the burst", read("cases", "burst.err")[-300:])
check(before.get("ok") == 30, "network: 30 connections at once before the UDP bursts", str(before))
check(after.get("ok") == 30, "network: still 30 after ten UDP bursts (no setup deadlocked)", str(after))

check(read("processes-after.txt").strip() == "", "no process from the test root remains", read("processes-after.txt")[:200])
check(all(ok(c) for c in ("rm-trapper", "rm-net", "volume-rm", "purge")),
      "the VMs and the volume were removed, and the test root purged", read("cases", "purge.err")[-200:])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
