#!/usr/bin/env python3
"""S01G validator (see test-s01g.sh). Prints the measurements, then the checks.

  validate_s01g.py EVIDENCE

The label "after" is S01G's build: its 64 and 128 connects must all succeed.
Any other label (the baseline) only records what the limit does."""
import collections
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


def lines(name):
    out = []
    for line in read("guest", f"{name}.out").splitlines():
        try:
            out.append(json.loads(line))
        except ValueError:
            pass
    return out


label = read("label.txt").strip()
connects = lines("connects")
pages = lines("pages")
print(f"label: {label}")
for c in connects:
    print(f"connects {c.get('step')} n={c.get('n')}: {c.get('results')} "
          f"median {c.get('okMedianSeconds')} s, slowest {c.get('okMaxSeconds')} s")
refused = collections.Counter()
for p in pages:
    refused.update({k: v for k, v in p.get("failedRequests", {}).items()})
    print(f"page {p.get('page')}: {p.get('outcome')} in {p.get('loadSeconds')} s; SYN-SENT peak "
          f"{p.get('synSentPeak')}, {p.get('samplesAboveLimit')}/{p.get('samples')} samples above 32; "
          f"failed {p.get('failedRequests')}")
print(f"failed requests, all pages: {dict(refused)}")

check(all(ok(c) for c in ("volume-create", "create", "start")), "the browser VM was created and started",
      read("cases", "start.err")[-300:])
check(", ready" in read("guest", "start-log.out"), "Chromium became ready", read("guest", "start-log.out")[-300:])


def step(name, n):
    return next((c for c in connects if c.get("step") == name and c.get("n") == n), {})


for name in ("before-bursts", "after-bursts"):
    c = step(name, 30)
    check(c.get("results") == {"ok": 30}, f"30 connects at once {name.replace('-', ' ')} all succeed", str(c))
if label == "after":
    for n in (64, 128):
        c = step("after-bursts", n)
        check(c.get("results") == {"ok": n}, f"{n} connects at once all succeed (the limit is 32)", str(c))
else:
    check(step("after-bursts", 64) and step("after-bursts", 128), "the 64 and 128 connects were measured")
check(sum(1 for p in pages if p.get("outcome") == "load") >= 5, "at least 5 pages loaded and were sampled",
      str([(p.get("page"), p.get("outcome")) for p in pages]))
check(all(ok(c) for c in ("stop", "rm", "volume-rm")), "the VM and the volume were removed")
check(read("workers-final.txt").strip() == "", "no worker remains", read("workers-final.txt")[:200])

failed = [c for c in checks if not c[0]]
for passed, text, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {text}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
