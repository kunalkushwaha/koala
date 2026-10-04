#!/usr/bin/env python3
"""Independent checks over W08A3 evidence: koala-manager's spool holds the
exact output of real lean and full guests (no client attached, across a
manager kill), serial capture, and exactly-once audit rows."""
import json
import sqlite3
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import validate_w08a1  # noqa: E402  (independent segment parser and inventory)


def main():
    evidence = Path(sys.argv[1])
    api, cli, spool = evidence / "api", evidence / "cli", evidence / "spool"
    checks = validate_w08a1.Checks()

    def body(name): return json.loads((api / f"{name}.json").read_text())

    validate_w08a1.inventory(checks, spool, "spool", payloads=False)
    db = sqlite3.connect(f"file:{spool / 'state' / 'state.sqlite3'}?mode=ro", uri=True)
    db.row_factory = sqlite3.Row

    def stream(run=None, execution=None, channel="stdout"):
        if execution:
            rows = db.execute("SELECT * FROM log_streams WHERE execution_id=? AND channel=?",
                              (execution, channel)).fetchall()
        else:
            rows = db.execute("SELECT * FROM log_streams WHERE run_id=? AND execution_id IS NULL "
                              "AND channel=?", (run, channel)).fetchall()
        checks.require(len(rows) == 1, f"one {channel} stream for {execution or run}")
        row = rows[0]
        data = b""
        for segment in db.execute("SELECT * FROM log_segments WHERE stream_id=? ORDER BY segment_index",
                                  (row["id"],)):
            for _, _, payload in validate_w08a1.parse(spool / "logs" / segment["file_name"],
                                                       segment["committed_bytes"]):
                data += payload
        gaps = [g["reason"] for g in db.execute("SELECT reason FROM log_gaps WHERE stream_id=?", (row["id"],))]
        return row, data, gaps

    # The lean job: exact stdout/stderr including terminal controls.
    job = body("job-op")
    checks.require(job["state"] == "succeeded" and job["result"]["executionState"] == "completed",
                   f"the lean job completed {job}")
    execution = job["result"]["executionId"]
    expected_out = b"".join(b"out %04d \x1b[2J\x01\n" % i for i in range(300))
    expected_err = b"".join(b"err %04d\n" % i for i in range(300))
    row, data, gaps = stream(execution=execution, channel="stdout")
    checks.require(data == expected_out and gaps == [] and row["state"] == "terminal",
                   f"job stdout exact ({len(data)} of {len(expected_out)} bytes, gaps {gaps})")
    row, data, gaps = stream(execution=execution, channel="stderr")
    checks.require(data == expected_err and gaps == [], f"job stderr exact ({len(data)} bytes)")

    # The full environment: a burst and a slow exec across a manager kill.
    burst = body("burst")["executionId"]
    expected = b"".join(b"burst-%d-abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz\n" % i
                        for i in range(2000))
    checks.require(body("burst-result")["state"] == "completed", "burst exec completed")
    _, data, gaps = stream(execution=burst)
    checks.require(data == expected and gaps == [], f"burst stdout exact ({len(data)} of {len(expected)})")
    slow = body("slow")["executionId"]
    checks.require(body("slow-result")["state"] == "completed", "slow exec completed across the kill")
    _, data, gaps = stream(execution=slow)
    expected = b"".join(b"slow-%d\n" % i for i in range(120))
    checks.require(data == expected and gaps == [],
                   f"slow stdout exact across the manager kill ({len(data)} of {len(expected)}, gaps {gaps})")
    log = (evidence / "manager.log").read_text()
    checks.require(log.count("log spool recovered") == 2, "the spool was recovered by both managers")

    # Serial: the full guest's console, as the worker mirrored it.
    inspect = json.loads((cli / "inspect.out").read_text())
    run = inspect["currentRunId"]
    _, serial, gaps = stream(run=run, channel="serial")
    mirrored = (evidence / "full-serial.log").read_bytes()
    checks.require(len(serial) > 1_000 and gaps == [], f"serial captured ({len(serial)} bytes)")
    shorter = min(len(serial), len(mirrored))
    checks.require(serial[:shorter] == mirrored[:shorter], "serial bytes match the worker's mirror")

    # Audit: each fact exactly once, correlated.
    rows = db.execute("SELECT * FROM audit_events").fetchall()
    keys = Counter((r["kind"], r["operation_id"], r["execution_id"]) for r in rows)
    checks.require(all(count == 1 for count in keys.values()), "no audit fact is duplicated")
    by_execution = Counter(r["execution_id"] for r in rows if r["kind"] == "execution.terminal")
    for item in (execution, burst, slow):
        checks.require(by_execution[item] == 1, f"execution.terminal once for {item}")
    vm = inspect["id"]
    kinds = Counter(r["kind"] for r in rows if r["vm_id"] == vm)
    for kind in ["vm.created", "vm.started", "vm.stopped", "vm.deleted"]:
        checks.require(kinds[kind] == 1, f"{kind} once for the full VM ({kinds[kind]})")
    started = [r for r in rows if r["kind"] == "vm.started" and r["vm_id"] == vm]
    checks.require(started[0]["run_id"] == run, "vm.started carries the run")
    checks.require(any(r["kind"] == "cleanup.completed" and r["vm_id"] == job["result"]["vmId"] for r in rows),
                   "the job's cleanup is audited")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    print(f"W08A3 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
