#!/usr/bin/env python3
"""S01H validator (see observe.sh). Finds the longest sleep in the power log,
then checks that the VM's network session came back after the full wake by
itself: the same helper process, a new route revision, and new UDP and TCP
flows, the published port and the attached exec all working.

  validate.py EVIDENCE"""
import datetime
import json
import os
import re
import sys

E = sys.argv[1]
MIN_SLEEP = 30 * 60   # a long sleep: at least 30 minutes
RECOVER = 180         # seconds after the full wake for everything to work
checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def stamped(name):
    out = []
    for line in read(name).splitlines():
        head, _, rest = line.partition(" ")
        try:
            out.append((float(head), rest))
        except ValueError:
            pass
    return out


def power():
    events = []
    for line in read("pmset-log.txt").splitlines():
        m = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) ([+-]\d{4}) (Sleep|DarkWake|Wake)\b", line)
        if m:
            at = datetime.datetime.strptime(m.group(1) + " " + m.group(2), "%Y-%m-%d %H:%M:%S %z").timestamp()
            events.append((at, m.group(3)))
    return events


events = power()
# A sleep runs from a Sleep entry to the next full Wake; DarkWakes in between
# are the maintenance wakes.
sleeps, start, dark = [], None, 0
for at, kind in events:
    if kind == "Sleep" and start is None:
        start, dark = at, 0
    elif kind == "DarkWake" and start is not None:
        dark += 1
    elif kind == "Wake" and start is not None:
        sleeps.append((start, at, dark))
        start = None
longest = max(sleeps, key=lambda s: s[1] - s[0], default=None)
if longest:
    asleep, woke, darkwakes = longest
    print(f"longest sleep: {datetime.datetime.fromtimestamp(asleep)} -> {datetime.datetime.fromtimestamp(woke)}"
          f" ({(woke - asleep) / 60:.0f} min, {darkwakes} DarkWakes)")
check(longest and longest[1] - longest[0] >= MIN_SLEEP, f"the Mac slept at least {MIN_SLEEP // 60} minutes, then woke fully",
      str([(round((w - s) / 60), d) for s, w, d in sleeps]))
if not longest:
    asleep = woke = float("inf")

probes = stamped("probes.log")
manager = stamped("manager-ts.log")
before = [(t, l) for t, l in probes if t < asleep]
after = [(t, l) for t, l in probes if woke <= t <= woke + RECOVER]
for kind in ("udp-ok", "tcp-ok", "http-200"):
    check(any(l == kind for _, l in before), f"before the sleep: {kind}")
    first = next((t for t, l in after if l == kind), None)
    check(first is not None, f"within {RECOVER} s of the full wake: {kind}",
          str([l for _, l in after][:12]))
    if first is not None:
        print(f"{kind} {first - woke:.0f} s after the full wake")

pids_before = {l for _, l in before if l.startswith("pid ")}
pids_after = {l for t, l in probes if t >= woke and l.startswith("pid ")}
check(len(pids_before) == 1 and pids_before == pids_after and pids_before != {"pid "},
      "the same network helper process before the sleep and after the wake (the session resumed)",
      f"before {pids_before} after {pids_after}")
states_after = {l for t, l in probes if t >= woke and l.startswith("state ")}
check(states_after == {"state Running"}, "the VM was Running after the wake", str(states_after))

sleep_logged = [t for t, l in manager if "uncertain (system sleep)" in l and asleep - 120 <= t <= woke]
wake_logged = [t for t, l in manager if "uncertain (system wake)" in l and asleep <= t <= woke + RECOVER]
revisions = [(t, l) for t, l in manager if re.search(r"host routes revision \d+", l) and t >= woke - 5]
check(sleep_logged, "the manager suspended the sessions for the sleep", str(sleep_logged[:3]))
check(wake_logged and revisions and revisions[0][0] >= wake_logged[-1],
      "after the full wake the manager logged a new route revision", f"wake {wake_logged[-1:]} revisions {revisions[:1]}")
print(f"manager: {len(sleep_logged)} sleep and {len(wake_logged)} wake suspensions during the sleep; "
      f"{sum(1 for _, l in manager if 'revision' in l)} revisions logged")

ticks = stamped("ticks.log")
numbers = [int(l[5:]) for _, l in ticks if l.startswith("tick-")]
check(numbers and numbers == list(range(1, len(numbers) + 1)) and ticks[-2:] and ticks[-1][1] == "exit 0"
      and any(l == "ticks-done" for _, l in ticks),
      "the attached exec ran through the sleep and exited 0", f"n={len(numbers)} last={ticks[-2:]}")
check(any(t >= woke for t, l in ticks if l.startswith("tick-")), "ticks continued after the wake")
# The CLI's status lines share the file (2>&1): the output line and exit 0.
after = read("cases", "exec-after.out").splitlines()
check("after-ok" in after and any(l.endswith("exited (exit 0)") for l in after), "exec after the session",
      str(after))
try:
    remaining = [i.get("name") for i in json.loads(read("cases", "list-after.json")).get("items", [])]
except ValueError:
    remaining = ["?"]
check("s01h-probe" not in remaining, "the probe VM was removed", str(remaining))

failed = [c for c in checks if not c[0]]
for passed, text, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {text}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
