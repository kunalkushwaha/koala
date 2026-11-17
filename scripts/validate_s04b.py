#!/usr/bin/env python3
"""S04B (#256): validates test-s04b.sh's evidence on the Mac
(docs/tasks/S04B.md). Ported from validate_l16.py: the density stages, the
endurance workload (every scheduled operation ran and none failed), the
faults as placed around the real sleeps (plan.json), each with its marker,
the trends of the sampler's series, the bounds, the host conditions (lid
open, on power, free space) and the final reconciliation. The logout/login
campaign is validated on its own (--logout). One PASS or FAIL line per
check, NOTE lines for facts that decide nothing, then a RESULT line.

  validate_s04b.py SCHEDULE EVIDENCE
  validate_s04b.py --logout EVIDENCE
  validate_s04b.py --self-test     (made-up evidence: one failure of each kind must FAIL)
"""
import json
import os
import statistics
import sys

KINDS = ("manager", "worker", "net", "broker", "extractor", "vz")
METRICS = ("count", "fds", "sockets", "threads", "footprintKiB")
# Bounded by design, checked against their bound instead of a trend:
#   the Virtualization processes' footprint: the guests' memory, at most each
#   VM's memory plus the manager's admission overhead (lean 192 MiB, full 256);
#   the log spool: logs.totalMiB; storage: the disks' capacities;
#   the database: retained rows (no code deletes executions, operations or runs);
#   the manager's log: it grows with each designed manager restart and sleep.
BOUNDED = {("vz", "footprintKiB")}
DATA_TRENDS = ("artifacts", "scratch", "state/network-diagnostics", "cli-transfers")
FILE_TRENDS = ("runDirs", "state/network-diagnostics", "state/logs")
# The run replaces these kinds' processes (each VM restart starts new ones), so
# their sums follow how many are young or old at the time, not whether any one
# grows: each process that lived PROCESS_MIN_MINUTES or more is checked against
# itself instead (#256's analysis: a helper steps once from 6 to about 14
# threads, then stays flat). Their counts are still checked as a sum.
# A koala-net warms up from about 14.5 to 20 MB over its first 30-40 minutes
# under load, then holds (#495): a younger process is still warming up, so it
# isn't judged. The schedule can lower it (processMinMinutes) for made-up data.
PROCESS_MIN_MINUTES = 40
PER_PROCESS = ("net", "worker")
PROCESS_METRICS = ("threads", "fds", "footprintKiB")
# Series that fill up until the log retention starts pruning: their first
# window starts after the retention period (schedule logsRetentionMinutes).
RETENTION_FILLED = ("files.state/logs",)
SERVICES, ENVIRONMENTS = 8, 2
LEAN, FULL = 256 + 192, 1024 + 256  # MiB: memory and admission overhead
MIN_FREE_RUN = 25e9


def load(evidence, name):
    path = os.path.join(evidence, name)
    if not os.path.exists(path):
        return []
    records = []
    for line in open(path):
        line = line.strip()
        if line:
            try:
                records.append(json.loads(line))
            except ValueError:
                records.append({"unreadable": line[:120]})
    return records


def load_json(evidence, name):
    try:
        return json.load(open(os.path.join(evidence, name)))
    except (OSError, ValueError):
        return None


def expected_counts(plan):
    m = plan["minutes"]
    return {
        "ticks": m,
        "job": m,
        "svc.http": SERVICES * m,
        "svc.exec": m,
        "stats": len(range(0, m, plan["statsEvery"])),
        "env.docker-run": ENVIRONMENTS * len(range(0, m, plan["statsEvery"])),
        "job.detach": len([i for i in range(m) if i % plan["attachEvery"] == 0 or i == m - 1]),
        "svc.rm": len([i for i in range(m) if i % plan["replaceEvery"] == plan["replaceEvery"] // 2]),
        "env.stop": len([i for i in range(m) if i % plan["fullRestartEvery"] == plan["fullRestartEvery"] // 2]),
    }


def series(samples):
    out = {}
    for s in samples:
        minute = s["minute"]
        for k in KINDS:
            entry = (s.get("kinds") or {}).get(k, {})
            for metric in METRICS:
                out.setdefault(f"{k}.{metric}", []).append((minute, entry.get(metric, 0)))
        out.setdefault("zombies", []).append((minute, s.get("zombies", 0)))
        out.setdefault("listeners", []).append((minute, sum((s.get("listeners") or {}).values())))
        out.setdefault("db.walBytes", []).append((minute, (s.get("db") or {}).get("walBytes", 0)))
        for part in DATA_TRENDS:
            out.setdefault(f"data.{part}", []).append((minute, (s.get("data") or {}).get(part, 0)))
        for part in FILE_TRENDS:
            out.setdefault(f"files.{part}", []).append((minute, (s.get("files") or {}).get(part, 0)))
    return out


def driver_checks(checks, records):
    for c in records:
        checks.append((bool(c.get("ok")), f"[{c.get('stage')}] {c.get('label')}", c.get("detail", "")))


def ops_by_kind(checks, ops):
    by_kind = {}
    for o in ops:
        by_kind.setdefault(o.get("kind", "?"), []).append(o)
    for kind in sorted(by_kind):
        failed = [o for o in by_kind[kind] if not o.get("ok")]
        checks.append((not failed, f"{kind}: {len(by_kind[kind]) - len(failed)} of {len(by_kind[kind])} succeeded",
                       json.dumps([{k: f.get(k) for k in ("minute", "target", "detail")} for f in failed[:3]])))


def validate(schedule, evidence):
    checks, notes = [], []

    def check(ok, label, detail=""):
        checks.append((bool(ok), label, detail))

    plan = schedule["endurance"]
    ops = load(evidence, "ops.jsonl")
    records = load(evidence, "checks.jsonl")
    faults = load(evidence, "faults.jsonl")
    markers = load(evidence, "markers.jsonl")
    ticks = load(evidence, "ticks.jsonl")
    telemetry = [t for t in load(evidence, "telemetry.jsonl") if "kinds" in t]
    density = load(evidence, "density.jsonl")
    placed = load_json(evidence, "plan.json")
    base = load_json(evidence, "baseline.json") or {}

    # The driver's own checks, one line each.
    driver_checks(checks, records)

    # Density.
    for kind, need in (("lean", 16), ("full", 4)):
        rows = [d for d in density if d.get("kind") == kind and "admitted" in d]
        ask = schedule[kind]["count"]
        check(rows and rows[0]["admitted"] >= min(need, ask),
              f"density {kind}: {rows[0]['admitted'] if rows else 0} of {ask} VMs ran", json.dumps(rows))
        if rows:
            notes.append(f"density {kind}: group start {rows[0]['groupSeconds']} s for {rows[0]['admitted']} VMs")
        tear = [d for d in density if d.get("kind") == kind and "teardownSeconds" in d]
        if tear:
            notes.append(f"density {kind}: removal {tear[0]['teardownSeconds']} s")

    # Every operation succeeded, by kind.
    ops_by_kind(checks, ops)

    # Every scheduled operation ran.
    counted = {k: 0 for k in expected_counts(plan)}
    for o in ops:
        if o.get("stage") != "endurance":
            continue
        kind = o.get("kind", "")
        key = "job" if kind.startswith("job.") and kind not in ("job.detach", "job.attach") else kind
        if key in counted:
            counted[key] += 1
    counted["ticks"] = len(ticks)
    for key, want in expected_counts(plan).items():
        check(counted[key] == want, f"endurance: {key} ran {counted[key]} times, as scheduled ({want})")
    if ticks:
        late = max(t.get("late", 0) for t in ticks)
        notes.append(f"endurance: the latest minute started {late:.0f} s late")

    # Faults, as placed around the sleeps: each ran and ended, with its marker.
    check(placed, "plan: plan.json written at the endurance stage's start")
    placed = placed or {"faults": [], "sleeps": [], "sleepsScheduled": 0}
    scheduled_others = [f for f in plan["faults"] if f["kind"] != "sleep"]
    check(len(placed["faults"]) == len(scheduled_others),
          f"plan: {len(placed['faults'])} of {len(scheduled_others)} scheduled faults placed")
    for f in placed["faults"]:
        if f.get("placed") is None:
            check(False, f"fault {f['kind']} (schedule minute {f['at']}): dropped, no room after the sleeps")
            continue
        found = [r for r in faults if r.get("kind") == f["kind"] and r.get("minute") == f["placed"] and r.get("end")]
        moved = f" (moved from {f['at']}: {', '.join(f['shifted'])})" if f.get("shifted") else ""
        check(found, f"fault {f['kind']} at minute {f['placed']} ran and ended{moved}",
              json.dumps(found[0] if found else faults[-2:])[:300])
    sleeps_wanted = len([f for f in plan["faults"] if f["kind"] == "sleep"])
    check(len(placed["sleeps"]) == sleeps_wanted, f"sleep: {len(placed['sleeps'])} of {sleeps_wanted} sleeps planned")
    for w in placed["sleeps"]:
        found = [r for r in faults if r.get("kind") == "sleep" and r.get("minute") == w["minute"] and r.get("end")]
        r = found[0] if found else {}
        check(w.get("inStage") and r and not r.get("skipped") and r.get("sleptAt") and r.get("wokeAt")
              and r.get("sleepSeconds", 0) >= 120,
              f"fault sleep at minute {w['minute']}: the Mac slept {r.get('sleepSeconds', 0)} s (at least 120) "
              f"and woke by itself", json.dumps({k: r.get(k) for k in ("skipped", "sleepnowExit", "sleepSeconds",
                                                                      "wake", "pmset")})[:400])
        if r.get("rebuiltSeconds") is not None:
            notes.append(f"sleep at minute {w['minute']}: every VM took a command again after {r['rebuiltSeconds']} s")
    for r in faults:
        check(any(m.get("kind") == r.get("kind") and m.get("minute") == r.get("minute") and m.get("time", 0) <= r.get("start", 0) + 1
                  for m in markers), f"marker: fault {r.get('kind')} at minute {r.get('minute')} has its marker")
        if r.get("kind") == "manager-kill":
            notes.append(f"manager kill: relaunched by {r.get('relaunch')}; VMs took commands after {r.get('rebuiltSeconds')} s")
        if r.get("kind") in ("update", "rollback") and r.get("refusal"):
            notes.append(f"runtime {r['kind']} at minute {r['minute']}: refused: {r['refusal'][:200]}")

    # Trends, over the endurance stage's samples.
    endurance = [t for t in telemetry if t.get("stage") == "endurance" and t.get("minute") is not None]
    trend = schedule["trend"]
    first = [t for t in endurance if trend["first"][0] <= t["minute"] < trend["first"][1]]
    last = [t for t in endurance if trend["last"][0] <= t["minute"] < trend["last"][1]]
    check(len(first) >= (trend["first"][1] - trend["first"][0]) * 0.8 and
          len(last) >= (trend["last"][1] - trend["last"][0]) * 0.8,
          f"telemetry: {len(first)} samples in the first window, {len(last)} in the last")
    if first and last:
        a, b = series(first), series(last)
        retention = schedule.get("logsRetentionMinutes", 60)
        width = trend["first"][1] - trend["first"][0]
        filled = series([t for t in endurance if retention <= t["minute"] < retention + width])
        for key in sorted(a):
            kind, _, metric = key.partition(".")
            if (kind, metric) in BOUNDED or (kind in PER_PROCESS and metric in PROCESS_METRICS):
                continue
            window, label = (filled, f"the window after the {retention}-minute log retention") \
                if key in RETENTION_FILLED and filled.get(key) else (a, "the first window")
            first_max = max(v for _, v in window[key])
            last_median = statistics.median(v for _, v in b[key])
            check(last_median <= first_max, f"trend {key}: the last window's median {last_median} is within "
                  f"{label}'s maximum {first_max}")
        for kind in PER_PROCESS:
            lives = {}
            for t in endurance:
                for p in t.get("procs") or []:
                    if p.get("kind") == kind:
                        lives.setdefault((p.get("pid"), p.get("start")), []).append((t["minute"], p))
            lived = schedule.get("processMinMinutes", PROCESS_MIN_MINUTES)
            long_lived = [rows for rows in lives.values() if rows[-1][0] - rows[0][0] >= lived]
            young = len(lives) - len(long_lived)
            if young:
                notes.append(f"trend {kind}, per process: {young} lived under {lived} minutes, still warming up; "
                             f"not judged")
            if not long_lived:
                continue
            for metric in PROCESS_METRICS:
                grew = []
                for rows in long_lived:
                    values = [p.get(metric, 0) for _, p in rows]
                    # A process that steps up once or twice under its first
                    # load and then holds is not growing; one that keeps
                    # setting new highs into its last quarter is. #256: steps
                    # came by 73% of a helper's life, at most 2 rises, and the
                    # last quarter at most 4.8% above the earlier peak.
                    quarter = max(1, len(values) * 3 // 4)
                    before, late = max(values[:quarter]), max(values[quarter:] or values[-1:])
                    highs = sum(1 for i in range(1, len(values)) if values[i] > max(values[:i]))
                    slack = 0 if metric == "footprintKiB" else 1
                    if highs >= 3 and late > before * 1.10 + slack:
                        grew.append(f"pid {rows[0][1].get('pid')}: {before} then {late} ({highs} new highs)")
                check(not grew, f"trend {kind}.{metric}, per process: none of the {len(long_lived)} that lived {lived} "
                      f"minutes or more kept growing into its last quarter", grew[:5])
        # The database: retained rows only.
        d0 = statistics.median(t["db"]["bytes"] for t in first)
        d1 = statistics.median(t["db"]["bytes"] for t in last)
        r0 = statistics.median(t["db"]["rows"] for t in first)
        r1 = statistics.median(t["db"]["rows"] for t in last)
        per_row = (d1 - d0) / (r1 - r0) if r1 > r0 else (0 if d1 <= d0 else float("inf"))
        check(per_row <= 4096, f"trend db.bytes: grows {int(d1 - d0)} bytes for {int(r1 - r0)} retained rows "
              f"({per_row:.0f} bytes a row, at most 4096)")

    # Bounds.
    bound = ((SERVICES + 1) * LEAN + ENVIRONMENTS * FULL) * 1024
    peak = max(((t.get("kinds") or {}).get("vz", {}).get("footprintKiB", 0) for t in endurance), default=0)
    check(peak <= bound, f"bound Virtualization footprint: peak {peak // 1024} MiB, at most the guests' memory and "
          f"overhead ({bound // 1024} MiB)")
    spool = max(((t.get("data") or {}).get("state/logs", 0) for t in telemetry), default=0)
    total_mib = schedule.get("logsTotalMiB", 256)
    check(spool <= total_mib * 1.1 * (1 << 20), f"bound log spool: peak {spool >> 20} MiB, at most logs.totalMiB "
          f"({total_mib} MiB, with 10% for segment granularity)")
    grown = max((t.get("managerLogBytes", 0) for t in telemetry), default=0) - base.get("managerLogBytes", 0)
    check(grown <= 1 << 20, f"bound manager log: grew {max(grown, 0) >> 10} KiB during the run, at most 1024 KiB")
    storage = max(((t.get("data") or {}).get("storage", 0) for t in endurance), default=0) \
        - base.get("storageAllocatedBytes", 0)
    capacity = (SERVICES * 1024 + SERVICES * 256 + 1024 + 1024 + ENVIRONMENTS * 8192) << 20
    check(storage <= capacity, f"bound storage: the run's peak {max(storage, 0) >> 30} GiB allocated, at most the "
          f"disks' capacities ({capacity >> 30} GiB)")

    # The host's conditions held: the lid open, on power, the disk not filled.
    every = load(evidence, "telemetry.jsonl")
    closed = [t["minute"] for t in telemetry if t.get("lid") == "closed"]
    check(not closed, f"host: the lid was open in every sample ({len(closed)} closed)", json.dumps(closed[:10]))
    battery = [t["minute"] for t in telemetry if not (t.get("power") or {}).get("ac", False)]
    check(not battery, f"host: on power in every sample ({len(battery)} on battery)", json.dumps(battery[:10]))
    low = min((t.get("freeBytes", 0) for t in telemetry), default=0)
    check(telemetry and low >= MIN_FREE_RUN, f"host: free space stayed above 25 GB (lowest {low / 1e9:.0f} GB)")
    thermal = sorted({line for t in telemetry for line in (t.get("thermal") or [])})
    for line in thermal[:5]:
        notes.append(f"host thermal: {line}")
    if telemetry:
        pressure = [t.get("pressureFreePercent") for t in telemetry if t.get("pressureFreePercent") is not None]
        notes.append(f"telemetry: {len(telemetry)} samples; free space {telemetry[0]['freeBytes'] / 1e9:.0f} → "
                     f"{telemetry[-1]['freeBytes'] / 1e9:.0f} GB; memory free {min(pressure, default=0)}% at least")
    if base.get("vzHost"):
        notes.append(f"host: Virtualization processes not Koala's (baseline): {', '.join(base['vzHost'])}")
    errors = [t for t in every if "error" in t]
    check(not errors, f"telemetry: no failed sample ({len(errors)})", json.dumps(errors[:2]))

    unreadable = [r for name in ("ops.jsonl", "checks.jsonl", "faults.jsonl", "markers.jsonl")
                  for r in load(evidence, name) if "unreadable" in r]
    check(not unreadable, "evidence: every record is readable", json.dumps(unreadable[:2]))
    stages = {c.get("stage") for c in records}
    for wanted in ("final", "final-cleanup"):
        check(wanted in stages, f"evidence: the {wanted} stage ran")
    return checks, notes


def validate_logout(evidence):
    checks, notes = [], []
    records = load(evidence, "checks.jsonl")
    driver_checks(checks, records)
    ops_by_kind(checks, load(evidence, "ops.jsonl"))
    left = load(evidence, "logout-left.jsonl")
    record = left[-1] if left else {}
    checks.append((bool(left) and not record.get("leftVMSide"),
                   "logout: no worker, network helper or Virtualization process of the session outlived the logout",
                   json.dumps(record)[:400]))
    if record:
        notes.append("logout: the manager came back " + ("by itself" if record.get("managerByItself")
                                                            else "with `koala system start`"))
    stages = {c.get("stage") for c in records}
    for wanted in ("logout-prepare", "logout-check"):
        checks.append((wanted in stages, f"evidence: the {wanted} stage ran", ""))
    return checks, notes


def report(checks, notes):
    for passed, label, detail in checks:
        print(("PASS " if passed else "FAIL ") + label + (f" -- {str(detail)[:400]}" if detail and not passed else ""))
    for note in notes:
        print("NOTE " + note)
    failed = sum(1 for c in checks if not c[0])
    print(f"RESULT {len(checks) - failed} passed, {failed} failed")
    return failed


def self_test():
    """Made-up evidence: clean, then with one failure of each kind; each must FAIL."""
    import tempfile
    schedule = {"lean": {"count": 4, "minutes": 1}, "full": {"count": 2, "minutes": 1},
                "endurance": {"minutes": 20, "statsEvery": 5, "attachEvery": 10, "replaceEvery": 10,
                              "fullRestartEvery": 10,
                              "faults": [{"kind": "manager-kill", "at": 3}, {"kind": "sleep", "at": 12}]},
                "trend": {"first": [0, 10], "last": [10, 20]}, "logsRetentionMinutes": 5,
                "processMinMinutes": 10}
    plan = schedule["endurance"]

    def write(directory, name, records):
        with open(os.path.join(directory, name), "w") as handle:
            for r in records:
                handle.write(json.dumps(r) + "\n")

    def evidence(directory, grow=False, fail_op=False, skip=False, no_wake=False, dropped=False, lid=False,
                 battery=False, no_marker=False, diagnostics=False, helper_grows=False, logs_grow=False,
                 warmup_cut=False):
        m = plan["minutes"]
        ops = []
        for i in range(m):
            ops.append({"stage": "endurance", "minute": i, "kind": "job.cache", "ok": not (fail_op and i == 7)})
            ops += [{"stage": "endurance", "minute": i, "kind": "svc.http", "ok": True}] * SERVICES
            ops.append({"stage": "endurance", "minute": i, "kind": "svc.exec", "ok": True})
            if i % 5 == 0:
                ops.append({"stage": "endurance", "minute": i, "kind": "stats", "ok": True})
                ops += [{"stage": "endurance", "minute": i, "kind": "env.docker-run", "ok": True}] * 2
            if i % 10 == 0 or i == m - 1:
                ops.append({"stage": "endurance", "minute": i, "kind": "job.detach", "ok": True})
            if i % 10 == 5 and not (skip and i == 15):
                ops.append({"stage": "endurance", "minute": i, "kind": "svc.rm", "ok": True})
                ops.append({"stage": "endurance", "minute": i, "kind": "env.stop", "ok": True})
        write(directory, "ops.jsonl", ops)
        write(directory, "ticks.jsonl", [{"minute": i, "late": 0} for i in range(m)])
        write(directory, "checks.jsonl", [{"stage": "final", "label": "x", "ok": True},
                                          {"stage": "final-cleanup", "label": "y", "ok": True}])
        sleep = {"kind": "sleep", "minute": 10, "start": 100, "end": 400, "sleptAt": 200,
                 "wokeAt": None if no_wake else 380, "sleepSeconds": 0 if no_wake else 180, "rebuiltSeconds": 1.2}
        write(directory, "faults.jsonl", [{"kind": "manager-kill", "minute": 3, "start": 10, "end": 20}, sleep])
        write(directory, "markers.jsonl", ([] if no_marker else [{"kind": "manager-kill", "minute": 3, "time": 10}])
              + [{"kind": "sleep", "minute": 10, "time": 100}])
        with open(os.path.join(directory, "plan.json"), "w") as handle:
            json.dump({"faults": [{"kind": "manager-kill", "at": 3, "placed": None if dropped else 3, "shifted": None}],
                       "sleeps": [{"wake": 0, "minute": 10, "end": 17, "inStage": True}], "sleepsScheduled": 1}, handle)
        with open(os.path.join(directory, "baseline.json"), "w") as handle:
            json.dump({"managerLogBytes": 1000, "storageAllocatedBytes": 1 << 30, "vzHost": ["998 started x"]}, handle)
        write(directory, "density.jsonl", [{"kind": "lean", "asked": 4, "admitted": 4, "groupSeconds": 1},
                                           {"kind": "full", "asked": 2, "admitted": 2, "groupSeconds": 1}])
        samples = []
        for i in range(m):
            fds = 50 + (i if grow else i % 3)
            # Two helpers. One lives the whole run and steps once, then stays flat
            # (clean) or keeps growing. The other is replaced at minute 10; the
            # new one steps higher, so in a clean run the sum rises while no
            # process grows.
            threads = 6 + i if helper_grows else (6 if i < 3 else 14)
            # warmup_cut: the first replaced helper climbs for its whole short life
            # (9 minutes, under processMinMinutes), as a koala-net warming up does.
            climb = {"footprintKiB": 14000 + 500 * i, "threads": 6 + i} if warmup_cut else {}
            second = {"pid": 901, "start": "b", "threads": 6, **climb} if i < 10 else \
                {"pid": 902, "start": "c", "threads": 6 if i < 12 else 15}
            procs = [{"kind": "net", "pid": 900, "start": "a", "threads": threads, "fds": 7, "footprintKiB": 14000},
                     {"kind": "net", "fds": 7, "footprintKiB": 14000} | second]
            # Log files fill until the retention prunes (minute 5), then hold.
            logs = 10 * i if logs_grow else (10 * i if i < 5 else 100 + (i % 3) * 10)
            samples.append({"minute": i, "stage": "endurance", "zombies": 0, "listeners": {}, "freeBytes": 1 << 40,
                            "lid": "closed" if lid and i == 12 else "open",
                            "power": {"ac": not (battery and i == 4), "percent": 100}, "thermal": [],
                            "managerLogBytes": 2000, "pressureFreePercent": 80,
                            "kinds": {"manager": {"count": 1, "fds": fds, "sockets": 5, "threads": 9, "footprintKiB": 1000},
                                      "vz": {"count": 10, "footprintKiB": 1000},
                                      "net": {"count": len(procs), "threads": sum(p["threads"] for p in procs)}},
                            "procs": procs,
                            "db": {"bytes": 1000 + 100 * i, "walBytes": 0, "rows": 10 + i},
                            "data": {"storage": (1 << 30) + (1 << 20), "state/logs": 1 << 20,
                                     "state/network-diagnostics": 4096 * (1 + (i if diagnostics else 0))},
                            "files": {"runDirs": 0, "state/logs": logs}})
        write(directory, "telemetry.jsonl", samples)

    def logout(directory, leftover=False):
        write(directory, "checks.jsonl", [{"stage": "logout-prepare", "label": "a", "ok": True},
                                          {"stage": "logout-check", "label": "b", "ok": True}])
        write(directory, "ops.jsonl", [{"kind": "logout.rm", "ok": True}])
        write(directory, "logout-left.jsonl", [{"managerByItself": False, "left": [],
                                                "leftVMSide": ["worker 123 x"] if leftover else []}])

    clean_cases = ("clean", "a helper cut off while warming up", "logout clean")
    cases = {"clean": {}, "a helper cut off while warming up": {"warmup_cut": True},
             "a growing series": {"grow": True}, "an unexpected failure": {"fail_op": True},
             "a skipped operation": {"skip": True}, "a sleep without its wake": {"no_wake": True},
             "a fault dropped from the plan": {"dropped": True}, "the lid closed in a sample": {"lid": True},
             "on battery in a sample": {"battery": True}, "a fault without its marker": {"no_marker": True},
             "growing network diagnostics": {"diagnostics": True},
             "a helper that keeps growing": {"helper_grows": True},
             "log files that keep growing after the retention": {"logs_grow": True}}
    results = []
    for label, flags in cases.items():
        with tempfile.TemporaryDirectory() as directory:
            evidence(directory, **flags)
            checks, _ = validate(schedule, directory)
            results.append((label, [c[1] for c in checks if not c[0]]))
    for label, flags in (("logout clean", {}), ("logout: a process left after logout", {"leftover": True})):
        with tempfile.TemporaryDirectory() as directory:
            logout(directory, **flags)
            checks, _ = validate_logout(directory)
            results.append((label, [c[1] for c in checks if not c[0]]))
    passed = 0
    for label, failed in results:
        good = (not failed) if label in clean_cases else bool(failed)
        passed += good
        print(("PASS " if good else "FAIL ") + f"self-test, {label}: "
              + ("no failure" if not failed else f"FAIL on {failed[:2]}"))
    print(f"RESULT {passed} passed, {len(results) - passed} failed")
    return 0 if passed == len(results) else 1


def main():
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    if sys.argv[1] == "--logout":
        checks, notes = validate_logout(sys.argv[2])
    else:
        checks, notes = validate(json.load(open(sys.argv[1])), sys.argv[2])
    sys.exit(1 if report(checks, notes) else 0)


if __name__ == "__main__":
    main()
