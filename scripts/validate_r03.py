#!/usr/bin/env python3
"""R03 (#258): check test-r03-linux.sh's evidence against the F11 budgets.

    validate_r03.py EVIDENCE_DIR BUDGETS_JSON
    validate_r03.py --self-test

Reads EVIDENCE_DIR/cli.log's tagged lines (r03_linux_user.sh and
r03_memory.py) and the audit records in manager-journal-full.log (their
recordedAt times give a start's phases), recomputes every statistic from the raw samples
(nearest-rank percentiles, as F11 requires), writes samples.json beside it,
and prints one PASS or FAIL line per check, NOTE lines for measures that
have no budget, and a RESULT line.

One VM at a time: no density on this host (the user, 2026-11-02).
The F11 budgets were set on the baseline Mac. A result from another host is
that host's: a pass or a miss is reported as it is, never moved.
"""
from datetime import datetime
import json
import math
import os
import re
import sys
from collections import defaultdict


def percentile(values, q):
    """Nearest rank: the smallest value with at least q of the samples at or below it."""
    ordered = sorted(values)
    return ordered[max(0, math.ceil(q * len(ordered)) - 1)]


def stats(values):
    if not values:
        return None
    return {"n": len(values), "min": min(values), "p50": percentile(values, 0.50),
            "p95": percentile(values, 0.95), "p99": percentile(values, 0.99), "max": max(values)}


def parse(text):
    data = {"samples": defaultdict(list), "results": defaultdict(list), "starts": [], "events": defaultdict(list),
            "mem": [], "manager": [], "machine": [], "host": [], "parts": None,
            "kernel": defaultdict(list), "analyze": [], "probe": [], "probed": False}
    for line in text.splitlines():
        f = line.split()
        if not f:
            continue
        tag = f[0]
        if tag == "sample" and len(f) >= 3 and f[2].isdigit():
            data["samples"][f[1]].append(int(f[2]))
        elif tag == "result" and len(f) >= 3:
            data["results"][f[1]].append(int(f[2]) if f[2].lstrip("-").isdigit() else -1)
        elif tag == "startclock" and len(f) == 4:
            data["starts"].append((f[1], f[2], float(f[3])))
        elif tag == "kernel" and len(f) == 3:  # L18: seconds, to milliseconds
            try:
                data["kernel"][f[1]].append(round(float(f[2]) * 1000))
            except ValueError:
                pass
        elif tag == "probe" and len(f) == 4:  # L18: a process's first sight
            data["probe"].append((float(f[1]), f[2]))
        elif tag == "probed":
            data["probed"] = True
        elif tag == "analyze":
            data["analyze"].append(line[len("analyze "):])
        elif tag == "parts":
            data["parts"] = set(f[1:])
        elif tag == "mem":
            if len(f) == 7:
                data["mem"].append({"name": f[1], "run": f[2], "totalKiB": int(f[3]), "guestKiB": int(f[4]),
                                    "overheadKiB": int(f[5]), "processes": int(f[6])})
            else:
                data["mem"].append({"name": f[1], "run": f[2], "missing": True})
        elif tag == "manager" and len(f) == 3:
            data["manager"].append({"pssKiB": int(f[1]), "ussKiB": int(f[2])})
        elif tag in ("machine", "host"):
            data[tag].append(line[len(tag) + 1:])
    return data


def audit(text, data):
    """The manager's audit records: each run's `network.attached` and
    `vm.started` times (seconds)."""
    for line in text.splitlines():
        start = line.find("koala-audit[")
        brace = line.find("{", start) if start >= 0 else -1
        if brace < 0:
            continue
        try:
            record = json.loads(line[brace:])
        except ValueError:
            continue
        if record.get("kind") in ("network.attached", "vm.started") and record.get("runId"):
            at = datetime.fromisoformat(record["recordedAt"].replace("Z", "+00:00")).timestamp()
            data["events"][record["runId"]].append((at, record["kind"]))


def probe_phases(data, measure):
    """L18: per start, the first sight of each kind of process after the
    CLI began and before `vm.started`, in milliseconds from the CLI's start."""
    out = defaultdict(list)
    for m, run, t0 in data["starts"]:
        if m != measure:
            continue
        events = dict((kind, t) for t, kind in data["events"].get(run, []))
        end = events.get("vm.started")
        if end is None:
            continue
        firsts = {}
        for t, kind in sorted(data["probe"]):
            if t0 <= t <= end and kind not in firsts:
                firsts[kind] = t
        for kind, t in firsts.items():
            out[kind].append(round((t - t0) * 1000))
        if "network.attached" in events:
            out["network.attached"].append(round((events["network.attached"] - t0) * 1000))
        out["vm.started"].append(round((end - t0) * 1000))
    return out


def phases(data, measure):
    """Per start, in milliseconds: the CLI's start to the run's network
    attaching (the manager's preparation), that to `vm.started` (the worker
    and the boot to readiness), and that to the CLI's return."""
    out = {"toNetwork": [], "networkToStarted": [], "startedToReturn": []}
    # A start's sample is the measure's sample at the same position (both
    # are printed once per start, in order).
    starts = [(run, t0) for m, run, t0 in data["starts"] if m == measure]
    samples = data["samples"].get(measure, [])
    paired = len(samples) == len(starts)
    for i, (run, t0) in enumerate(starts):
        events = dict((kind, t) for t, kind in data["events"].get(run, []))
        if "network.attached" not in events or "vm.started" not in events:
            continue
        n, v = events["network.attached"], events["vm.started"]
        out["toNetwork"].append(round((n - t0) * 1000))
        out["networkToStarted"].append(round((v - n) * 1000))
        if paired:
            out["startedToReturn"].append(round((t0 + samples[i] / 1000 - v) * 1000))
    return out


def validate(evidence, budgets_path, write=True):
    data = parse(open(os.path.join(evidence, "cli.log")).read())
    journal = os.path.join(evidence, "manager-journal-full.log")
    if os.path.exists(journal):
        audit(open(journal, errors="replace").read(), data)
    contract = json.load(open(budgets_path))
    budget = contract["budgets"]
    memory = contract["admission"]["memory"]
    checks, notes = [], []

    def check(ok, label, detail=""):
        checks.append((bool(ok), label, detail))

    def s(name):
        return stats(data["samples"].get(name, []))

    def within(name, count, limit, label):
        st = s(name)
        # Only successful calls are a measurement: a failed start can be fast
        # (R05B2's first run "passed" its budgets with every start refused).
        ok = data["results"].get(name, [])
        check(st is not None and st["n"] == count and st["p95"] <= limit
              and len(ok) == count and all(rc == 0 for rc in ok),
              f"{label}: p95 <= {limit} ms over {count} successful calls (F11 budget)",
              json.dumps({"stats": st, "failed": sum(1 for rc in ok if rc != 0)}) if st else "no samples")

    for line in data["machine"]:
        notes.append("machine " + line)
    for line in data["host"]:
        notes.append("host " + line)

    every = {"lean", "full", "idle", "disks"}
    ran = data["parts"] if data["parts"] is not None else every
    check(ran >= every, "every part ran (a partial run is never a pass)", " ".join(sorted(every - ran)))
    check(data["results"].get("setup") == [0], "the manager is installed and running")
    expected_failures = set()
    failed = {k: v for k, v in data["results"].items()
              if k not in expected_failures and any(rc != 0 for rc in v)}
    total = sum(len(v) for k, v in data["results"].items() if k not in expected_failures)
    check(not failed, f"every timed or checked call succeeded ({total} calls)", json.dumps(failed))

    # Performance on one VM.
    within("lean.start.warm", contract["releaseAcceptance"]["leanWarmSequentialTrials"],
           budget["leanWarmReadinessP95Milliseconds"], "lean warm readiness")
    within("full.start.warm", contract["releaseAcceptance"]["fullWarmSequentialTrials"],
           budget["fullWarmReadinessP95Milliseconds"], "full warm readiness")
    within("lean.stop", 20, budget["leanSingleStopP95Milliseconds"], "lean stop")
    within("full.stop", 10, budget["fullGracefulStopP95Milliseconds"], "full graceful stop")
    for name in ("lean.start.cold", "full.start.cold", "lean.exec.single", "full.exec.single",
                 "create.lean", "create.full"):
        if s(name):
            notes.append(f"{name} ms {json.dumps(s(name))}")
    for measure in ("lean.start.warm", "full.start.warm"):
        ph = phases(data, measure)
        if ph["toNetwork"]:
            notes.append(f"{measure} phases ms: the CLI to the network attached {json.dumps(stats(ph['toNetwork']))}; "
                         f"that to vm.started {json.dumps(stats(ph['networkToStarted']))}; "
                         f"that to the CLI's return {json.dumps(stats(ph['startedToReturn']))}")
    # L18: a kernel experiment's functional check (the opt-in "func" part).
    if "func" in ran:
        steps = ("create", "start", "exec", "dns", "tcp", "cp-in", "cp-guest-sum", "cp-out", "cp-same", "rm")
        func = {k: data["results"].get(f"func.{k}") for k in steps}
        check(all(v == [0] for v in func.values()),
              "the lean guest's exec, DNS, TCP and 4 MiB transfers both ways work", json.dumps(func))
    # L18 E5: a (trimmed) full guest still runs a container.
    if "funcfull" in ran:
        steps = ("start", "cp", "import", "docker", "stop")
        ff = {k: data["results"].get(f"funcfull.{k}") for k in steps}
        check(all(v == [0] for v in ff.values()), "the full guest still runs a Docker container", json.dumps(ff))
    # L18: the lean guest's memory, three boots, at 30, 60 and 120 s each.
    if "memsamples" in ran:
        guest = {m["name"]: round(m["guestKiB"] / 1024) for m in data["mem"]
                 if m["name"].startswith("mem-r") and not m.get("missing")}
        koala = [round(m["overheadKiB"] / 1024) for m in data["mem"]
                 if m["name"].startswith("mem-r") and not m.get("missing")]
        if guest:
            notes.append(f"lean guest memory MiB, three boots at 30/60/120 s: {json.dumps(guest)}; "
                         f"stats {json.dumps(stats(list(guest.values())))}; Koala's {json.dumps(stats(koala))}")
        check(len(guest) == 9, "the guest's memory was sampled nine times", json.dumps(guest))
    # L18 E4: the lean guest's host memory after 200 MiB filled and freed.
    if "fpr" in ran:
        fpr = {m["name"]: round(m["totalKiB"] / 1024) for m in data["mem"]
               if m["name"].startswith("fpr-") and not m.get("missing")}
        notes.append("free-page reporting: the lean VM's memory MiB (guest + Koala), idle, then after "
                     "200 MiB filled and freed, then after the guest dropped its cache: " + json.dumps(fpr))
        check(len(fpr) == 7, "the fill's and the cache drop's memory were sampled seven times", json.dumps(fpr))
    # L18: a diagnostic run's process timeline (each from the CLI's start).
    if data["probed"]:
        for measure in ("lean.start.warm", "full.start.warm"):
            pp = probe_phases(data, measure)
            order = sorted(pp, key=lambda k: percentile(pp[k], 0.5))
            if order:
                notes.append(f"{measure} timeline, p50 ms from the CLI's start: " + "; ".join(
                    f"{k} {percentile(pp[k], 0.5)} (n {len(pp[k])})" for k in order))
    # L18 (#308): the guest kernel's own boot time, and the full guest's
    # systemd-analyze.
    for measure, values in sorted(data["kernel"].items()):
        notes.append(f"{measure} kernel boot ms (console, Freeing unused kernel image) {json.dumps(stats(values))}")
    for line in data["analyze"]:
        notes.append("systemd-analyze " + line)
    # A blank disk's creation: `create --wait` as a whole, not the clone alone.
    for size in (1024, 8192):
        if s(f"disk.create.{size}"):
            notes.append(f"create --wait with a {size} MiB blank disk ms {json.dumps(s(f'disk.create.{size}'))} "
                         f"(the whole command; F11's {budget['diskCloneP95Milliseconds']} ms budget is the clone "
                         f"alone, which this host does not time separately: not a measurement of that budget)")

    # Memory: idle footprint and Koala's overhead per VM.
    mem = {m["name"]: m for m in data["mem"]}
    missing = [m["name"] for m in data["mem"] if m.get("missing")]
    check(not missing, "every running VM's processes were found and measured", " ".join(missing))
    for name, guest_mib, ceiling, overhead_mib in (
            ("lean1", 256, budget["leanIdleAttributableMiB"], memory["leanPerVMOverheadMiB"]),
            ("full1", 1024, budget["fullIdleAttributableMiB"], memory["fullPerVMOverheadMiB"])):
        m = mem.get(name)
        if not m or m.get("missing"):
            check(False, f"{name}: idle memory measured")
            continue
        total = m["guestKiB"] / 1024 + m["overheadKiB"] / 1024
        check(total <= ceiling, f"{name}: idle footprint {total:.0f} MiB <= {ceiling} MiB (F11 budget)",
              json.dumps(m))
        check(m["overheadKiB"] / 1024 <= overhead_mib,
              f"{name}: Koala's overhead {m['overheadKiB'] / 1024:.0f} MiB <= the admission allowance {overhead_mib} MiB",
              json.dumps(m))
        notes.append(f"{name} idle: guest {m['guestKiB'] / 1024:.0f} MiB of {guest_mib}, Koala "
                     f"{m['overheadKiB'] / 1024:.0f} MiB over {m['processes']} processes")

    # Many at once.
    if data["manager"]:
        notes.append(f"the manager's memory when idle: PSS {data['manager'][0]['pssKiB']} KiB, "
                     f"its own (USS) {data['manager'][0]['ussKiB']} KiB")

    if write:
        json.dump({"samples": {k: v for k, v in data["samples"].items()},
                   "statistics": {k: stats(v) for k, v in data["samples"].items()},
                   "memory": data["mem"], "manager": data["manager"], "machine": data["machine"],
                   "host": data["host"], "percentileMethod": "nearest-rank",
                   "kernelBootMilliseconds": dict(data["kernel"]), "systemdAnalyze": data["analyze"]},
                  open(os.path.join(evidence, "samples.json"), "w"), indent=2, sort_keys=True)
    for note in notes:
        print("NOTE " + note)
    for ok, label, detail in checks:
        print(("PASS " if ok else "FAIL ") + label + (f" -- {detail}" if detail and not ok else ""))
    failed_checks = [c for c in checks if not c[0]]
    print(f"RESULT {len(checks) - len(failed_checks)} passed, {len(failed_checks)} failed")
    return not failed_checks


def self_test():
    ok = True

    def expect(cond, label):
        nonlocal ok
        print(("PASS " if cond else "FAIL ") + label)
        ok = ok and cond

    expect(percentile([5, 1, 4, 2, 3], 0.95) == 5, "nearest rank: p95 of 5 samples is the largest")
    expect(percentile(list(range(1, 21)), 0.95) == 19, "nearest rank: p95 of 1..20 is 19")
    expect(percentile(list(range(1, 11)), 0.50) == 5, "nearest rank: p50 of 1..10 is 5")
    d = parse("sample a 10\nsample a x\nresult a 0\nmem lean1 r1 1000 200 800 4\nmem lean2 - missing 0\n"
              "startclock m r1 100.000\nsample m 2000\nmanager 10 5\nparts lean full\n"
              "kernel lean.start.warm 0.125073\nkernel lean.start.warm x\nanalyze Startup finished in 1s\n")
    audit('2026-11-02T08:44:44 h koala-audit[1]: {"kind":"network.attached","runId":"r1",'
          '"recordedAt":"1970-01-01T00:01:40.500Z"}\n'
          'x koala-audit[1]: {"kind":"vm.started","runId":"r1","recordedAt":"1970-01-01T00:01:41.250Z"}\n'
          'x koala-audit[1]: not json\n', d)
    expect(d["samples"]["a"] == [10], "a sample that isn't a number is ignored")
    expect(d["mem"][0]["overheadKiB"] == 800 and d["mem"][1].get("missing"), "memory lines and a missing run")
    expect(phases(d, "m") == {"toNetwork": [500], "networkToStarted": [750], "startedToReturn": [750]},
           "phases from the audit records and the CLI's sample")
    expect(d["manager"] == [{"pssKiB": 10, "ussKiB": 5}] and d["parts"] == {"lean", "full"},
           "the manager's memory and the parts that ran")
    expect(d["kernel"]["lean.start.warm"] == [125] and d["analyze"] == ["Startup finished in 1s"],
           "the kernel's boot time in ms, a bad value ignored, and systemd-analyze lines")
    d["probe"] = [(100.2, "sandbox"), (100.3, "worker"), (100.6, "hypervisor"), (99.0, "worker"), (100.4, "worker")]
    expect(dict(probe_phases(d, "m")) == {"sandbox": [200], "worker": [300], "hypervisor": [600],
                                          "network.attached": [500], "vm.started": [1250]},
           "the probe's first sight of each kind within a start, from the CLI's start")
    print(f"RESULT {'all passed' if ok else 'failed'}")
    return ok


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(0 if self_test() else 1)
    sys.exit(0 if validate(sys.argv[1], sys.argv[2]) else 1)
