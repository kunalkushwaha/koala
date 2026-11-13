#!/usr/bin/env python3
"""L20: a summary of the weeks-long run (docs/tasks/L20.md) for a period,
from OUT/ops.jsonl and OUT/telemetry.jsonl. Per kind of operation: the
count, failures, median and p95 seconds; the telemetry's growing figures at
the period's start and end; and the last failures.

  l20_report.py OUT [--days N]     the last N days (default: everything)
"""
import json
import os
import statistics
import sys
import time


def load(path, since):
    records = []
    try:
        for line in open(path):
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if record.get("time", 0) >= since:
                records.append(record)
    except OSError:
        pass
    return records


def p95(values):
    values = sorted(values)
    return values[min(len(values) - 1, int(round(0.95 * (len(values) - 1))))]


def when(t):
    return time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(t))


def figures(sample):
    kinds = sample.get("kinds", {})
    db = sample.get("db", {})
    data = sample.get("data", {})
    row = {f"{k} PSS MiB": round(v["pssKiB"] / 1024, 1) for k, v in sorted(kinds.items())}
    row.update({f"{k} fds": v["fds"] for k, v in sorted(kinds.items())})
    row["store MiB"] = round((db.get("bytes") or 0) / 2**20, 1)
    row["store WAL MiB"] = round((db.get("walBytes") or 0) / 2**20, 1)
    row["store rows"] = db.get("rows")
    for part in ("logs", "state/logs", "storage"):
        if data.get(part) is not None:
            row[f"{part} MiB"] = round(data[part] / 2**20, 1)
    row["zombies"] = sample.get("zombies")
    return row


def main():
    out = sys.argv[1]
    days = float(sys.argv[sys.argv.index("--days") + 1]) if "--days" in sys.argv else None
    since = time.time() - days * 86400 if days else 0
    ops = load(os.path.join(out, "ops.jsonl"), since)
    samples = [s for s in load(os.path.join(out, "telemetry.jsonl"), since) if "kinds" in s]
    if not ops:
        print("no operations recorded in the period")
        return
    print(f"L20 run: {when(ops[0]['time'])} to {when(ops[-1]['time'])}, "
          f"{len(ops)} operations, {len(samples)} telemetry samples\n")
    kinds = {}
    for record in ops:
        kinds.setdefault(record["kind"], []).append(record)
    print(f"{'OPERATION':<15}{'COUNT':>7}{'FAILED':>8}{'MEDIAN S':>10}{'P95 S':>9}{'MAX S':>9}")
    for kind, records in sorted(kinds.items()):
        seconds = [r["seconds"] for r in records]
        failed = sum(1 for r in records if not r["ok"])
        print(f"{kind:<15}{len(records):>7}{failed:>8}{statistics.median(seconds):>10.2f}"
              f"{p95(seconds):>9.2f}{max(seconds):>9.2f}")
    if samples:
        first, last = figures(samples[0]), figures(samples[-1])
        print(f"\n{'FIGURE':<28}{'START':>12}{'END':>12}")
        for key in sorted(set(first) | set(last)):
            print(f"{key:<28}{str(first.get(key, '-')):>12}{str(last.get(key, '-')):>12}")
    failures = [r for r in ops if not r["ok"]]
    if failures:
        print(f"\nLast failures ({len(failures)} in all):")
        for r in failures[-10:]:
            detail = r["detail"].replace("\n", " ")[:160]
            print(f"  {when(r['time'])}  {r['kind']} {r['target']}: {detail}")
    restarts = [r for r in ops if r["kind"] == "restart-found"]
    if restarts:
        print(f"\nRestarts found: {len(restarts)} (VMs not running at a tick, started again)")


if __name__ == "__main__":
    main()
