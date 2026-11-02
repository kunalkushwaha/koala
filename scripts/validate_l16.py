#!/usr/bin/env python3
"""L16: validates test-l16.sh's evidence (docs/tasks/L16.md): the density
stages, the endurance workload (every scheduled operation ran and none
failed), the faults, the trends of the sampler's series, the final
reconciliation and the logout/login campaign. One PASS or FAIL line per
check, NOTE lines for facts that decide nothing, then a RESULT line.

  validate_l16.py SCHEDULE EVIDENCE
  validate_l16.py --self-test     (made-up evidence: one failure of each kind must FAIL)
"""
import json
import os
import statistics
import sys

KINDS = ("manager", "worker", "confine-outer", "confine-inner", "hypervisor", "virtiofsd",
         "net-session", "net-device", "broker")
METRICS = ("count", "fds", "sockets", "threads", "pssKiB")
# Bounded by design, checked against their bound instead of a trend:
#   hypervisor PSS: the guests' memory, at most each VM's memory plus its overhead;
#   the log spool: logs.totalMiB; storage: the disks' capacities;
#   the database: retained rows (no code deletes executions, operations or runs).
# Not trends: the guests' memory (bounded below), and the manager's log,
# which grows with each designed manager restart (bounded below).
BOUNDED = {("hypervisor", "pssKiB"), ("data", "logs")}
SERVICES, ENVIRONMENTS = 8, 2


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


def series(samples, kinds=KINDS, metrics=METRICS):
    out = {}
    for s in samples:
        for k in kinds:
            entry = (s.get("kinds") or {}).get(k, {})
            for metric in metrics:
                out.setdefault(f"{k}.{metric}", []).append((s["minute"], entry.get(metric, 0)))
        out.setdefault("zombies", []).append((s["minute"], s.get("zombies", 0)))
        out.setdefault("listeners", []).append((s["minute"], sum((s.get("listeners") or {}).values())))
        out.setdefault("db.walBytes", []).append((s["minute"], (s.get("db") or {}).get("walBytes", 0)))
        for part in ("artifacts", "scratch", "logs"):
            out.setdefault(f"data.{part}", []).append((s["minute"], (s.get("data") or {}).get(part, 0)))
    return out


def validate(schedule, evidence):
    checks, notes = [], []

    def check(ok, label, detail=""):
        checks.append((bool(ok), label, detail))

    plan = schedule["endurance"]
    ops = load(evidence, "ops.jsonl")
    driver_checks = load(evidence, "checks.jsonl")
    faults = load(evidence, "faults.jsonl")
    ticks = load(evidence, "ticks.jsonl")
    telemetry = [t for t in load(evidence, "telemetry.jsonl") if "kinds" in t]
    density = load(evidence, "density.jsonl")

    # The driver's own checks, one line each.
    for c in driver_checks:
        check(c.get("ok"), f"[{c.get('stage')}] {c.get('label')}", c.get("detail", ""))

    # Density.
    for kind, need in (("lean", 16), ("full", 4)):
        rows = [d for d in density if d.get("kind") == kind and "admitted" in d]
        ask = schedule[kind]["count"]
        check(rows and rows[0]["admitted"] >= min(need, ask), f"density {kind}: {rows[0]['admitted'] if rows else 0} of {ask} VMs ran",
              json.dumps(rows))
        if rows:
            notes.append(f"density {kind}: group start {rows[0]['groupSeconds']} s for {rows[0]['admitted']} VMs")
        tear = [d for d in density if d.get("kind") == kind and "teardownSeconds" in d]
        if tear:
            notes.append(f"density {kind}: removal {tear[0]['teardownSeconds']} s")

    # Every operation succeeded, by kind.
    by_kind = {}
    for o in ops:
        by_kind.setdefault(o.get("kind", "?"), []).append(o)
    for kind in sorted(by_kind):
        failed = [o for o in by_kind[kind] if not o.get("ok")]
        check(not failed, f"{kind}: {len(by_kind[kind]) - len(failed)} of {len(by_kind[kind])} succeeded",
              json.dumps([{k: f.get(k) for k in ("minute", "target", "detail")} for f in failed[:3]]))

    # Every scheduled operation ran.
    endurance_ops = [o for o in ops if o.get("stage") == "endurance"]
    counted = {k: 0 for k in expected_counts(plan)}
    for o in endurance_ops:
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

    # Faults: each scheduled one ran and ended.
    for f in plan["faults"]:
        found = [r for r in faults if r.get("kind") == f["kind"] and r.get("minute") == f["at"] and r.get("end")]
        check(found, f"fault {f['kind']} at minute {f['at']} ran and ended",
              json.dumps(found[0] if found else faults[-2:])[:300])

    # Trends, over the endurance stage's samples.
    endurance = [t for t in telemetry if t.get("stage") in ("endurance",) and t.get("minute") is not None]
    trend = schedule["trend"]
    first = [t for t in endurance if trend["first"][0] <= t["minute"] < trend["first"][1]]
    last = [t for t in endurance if trend["last"][0] <= t["minute"] < trend["last"][1]]
    check(len(first) >= (trend["first"][1] - trend["first"][0]) * 0.8 and
          len(last) >= (trend["last"][1] - trend["last"][0]) * 0.8,
          f"telemetry: {len(first)} samples in the first window, {len(last)} in the last")
    if first and last:
        a, b = series(first), series(last)
        for key in sorted(a):
            if tuple(key.split(".", 1)) in BOUNDED:
                continue
            first_max = max(v for _, v in a[key])
            last_median = statistics.median(v for _, v in b[key])
            check(last_median <= first_max, f"trend {key}: the last hour's median {last_median} is within the first hour's "
                  f"maximum {first_max}")
        # The database: retained rows only.
        d0 = statistics.median(t["db"]["bytes"] for t in first)
        d1 = statistics.median(t["db"]["bytes"] for t in last)
        r0 = statistics.median(t["db"]["rows"] for t in first)
        r1 = statistics.median(t["db"]["rows"] for t in last)
        per_row = (d1 - d0) / (r1 - r0) if r1 > r0 else (0 if d1 <= d0 else float("inf"))
        check(per_row <= 4096, f"trend db.bytes: grows {int(d1 - d0)} bytes for {int(r1 - r0)} retained rows "
              f"({per_row:.0f} bytes a row, at most 4096)")
    # Bounds.
    lean_bound = (256 + 192) * 1024
    bound = (SERVICES + 1) * lean_bound + ENVIRONMENTS * (1024 + 256) * 1024
    peak = max(((t.get("kinds") or {}).get("hypervisor", {}).get("pssKiB", 0) for t in endurance), default=0)
    check(peak <= bound, f"bound hypervisor PSS: peak {peak // 1024} MiB, at most the guests' memory and overhead "
          f"({bound // 1024} MiB)")
    spool = max(((t.get("data") or {}).get("state/logs", 0) for t in telemetry), default=0)
    total_mib = schedule.get("logsTotalMiB", 256)
    check(spool <= total_mib * 1.1 * (1 << 20), f"bound log spool: peak {spool >> 20} MiB, at most logs.totalMiB "
          f"({total_mib} MiB, with 10% for segment granularity)")
    manager_log = max(((t.get("data") or {}).get("logs", 0) for t in telemetry), default=0)
    check(manager_log <= 1 << 20, f"bound manager log: peak {manager_log >> 10} KiB, at most 1024 KiB")
    storage = max(((t.get("data") or {}).get("storage", 0) for t in endurance), default=0)
    capacity = (SERVICES * 1024 + SERVICES * 256 + 1024 + 1024 + ENVIRONMENTS * 8192) << 20
    check(storage <= capacity, f"bound storage: peak {storage >> 30} GiB allocated, at most the disks' capacities "
          f"({capacity >> 30} GiB)")
    if telemetry:
        notes.append(f"telemetry: {len(telemetry)} samples; free space {telemetry[0]['freeBytes'] >> 30} → "
                     f"{telemetry[-1]['freeBytes'] >> 30} GiB; user slice memory "
                     f"{(telemetry[0].get('sliceMemory') or 0) >> 20} → {(telemetry[-1].get('sliceMemory') or 0) >> 20} MiB")
    errors = [t for t in load(evidence, "telemetry.jsonl") if "error" in t]
    check(not errors, f"telemetry: no failed sample ({len(errors)})", json.dumps(errors[:2]))

    # The logout campaign's root side.
    logout = load(evidence, "logout-root.jsonl")
    check(logout and not logout[-1].get("left"), "logout: nothing of the user's is left after terminate-user",
          json.dumps(logout[-1] if logout else {}))
    unreadable = [r for name in ("ops.jsonl", "checks.jsonl", "faults.jsonl") for r in load(evidence, name)
                  if "unreadable" in r]
    check(not unreadable, "evidence: every record is readable", json.dumps(unreadable[:2]))
    stages = {c.get("stage") for c in driver_checks}
    for wanted in ("final", "logout-check"):
        check(wanted in stages, f"evidence: the {wanted} stage ran")
    return checks, notes


def report(checks, notes):
    for passed, label, detail in checks:
        print(("PASS " if passed else "FAIL ") + label + (f" -- {detail}" if detail and not passed else ""))
    for note in notes:
        print("NOTE " + note)
    failed = sum(1 for c in checks if not c[0])
    print(f"RESULT {len(checks) - failed} passed, {failed} failed")
    return failed


def self_test():
    """Made-up evidence: clean, then with one failure of each kind; each must FAIL."""
    import tempfile
    schedule = {"lean": {"count": 4, "minutes": 1}, "full": {"count": 2, "minutes": 1},
                "endurance": {"minutes": 20, "suspendSeconds": 1, "statsEvery": 5, "attachEvery": 10,
                              "replaceEvery": 10, "fullRestartEvery": 10, "faults": [{"kind": "manager-kill", "at": 3}]},
                "trend": {"first": [0, 10], "last": [10, 20]}}
    plan = schedule["endurance"]

    def write(directory, name, records):
        with open(os.path.join(directory, name), "w") as handle:
            for r in records:
                handle.write(json.dumps(r) + "\n")

    def evidence(directory, grow=False, fail_op=False, leftover=False, skip=False):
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
                                          {"stage": "logout-check", "label": "y", "ok": True}])
        write(directory, "faults.jsonl", [{"kind": "manager-kill", "minute": 3, "end": 1}])
        write(directory, "density.jsonl", [{"kind": "lean", "asked": 4, "admitted": 4, "groupSeconds": 1},
                                           {"kind": "full", "asked": 2, "admitted": 2, "groupSeconds": 1}])
        samples = []
        for i in range(m):
            fds = 50 + (i if grow else i % 3)
            samples.append({"minute": i, "stage": "endurance", "zombies": 0, "listeners": {}, "freeBytes": 1 << 40,
                            "kinds": {"manager": {"count": 1, "fds": fds, "sockets": 5, "threads": 9, "pssKiB": 1000},
                                      "hypervisor": {"count": 10, "pssKiB": 1000}},
                            "db": {"bytes": 1000 + 100 * i, "walBytes": 0, "rows": 10 + i},
                            "data": {"storage": 1 << 30, "state/logs": 1 << 20}})
        write(directory, "telemetry.jsonl", samples)
        write(directory, "logout-root.jsonl", [{"left": ["koala-manager 123"] if leftover else []}])

    cases = {"clean": {}, "a growing series": {"grow": True}, "an unexpected failure": {"fail_op": True},
             "a process left after logout": {"leftover": True}, "a skipped operation": {"skip": True}}
    results = []
    for label, flags in cases.items():
        with tempfile.TemporaryDirectory() as directory:
            evidence(directory, **flags)
            checks, _ = validate(schedule, directory)
            failed = [c[1] for c in checks if not c[0]]
            results.append((label, failed))
    ok = True
    for label, failed in results:
        good = (not failed) if label == "clean" else bool(failed)
        ok &= good
        print(("PASS " if good else "FAIL ") + f"self-test, {label}: " + ("no failure" if not failed else f"FAIL on {failed[:2]}"))
    print(f"RESULT {sum(1 for l, f in results if (not f) == (l == 'clean'))} passed, "
          f"{sum(1 for l, f in results if (not f) != (l == 'clean'))} failed")
    return 0 if ok else 1


def main():
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    schedule = json.load(open(sys.argv[1]))
    checks, notes = validate(schedule, sys.argv[2])
    sys.exit(1 if report(checks, notes) else 0)


if __name__ == "__main__":
    main()
