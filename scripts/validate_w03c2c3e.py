#!/usr/bin/env python3
import json
import os
import sqlite3
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W03C2C3E validation failed: {message}")


RW_NAMES = {".", "copied.txt", "marker.txt", "victim-link", "private-disk-link",
            "relative-link", "root-link"}


def main():
    evidence = Path(sys.argv[1])
    report = json.loads((evidence / "case" / "share-retention.json").read_text())
    checks = Checks()
    cases = {c["name"]: c for c in report["cases"]}
    checks.require(set(cases) == {"success", "timeout"}, "both cases")
    checks.require(cases["success"]["operationState"] == "succeeded"
                   and cases["success"]["executionReason"] == "exited", "success outcome")
    checks.require(cases["timeout"]["operationState"] == "failed"
                   and cases["timeout"]["operationErrorCode"] == "EXECUTION_TIMED_OUT"
                   and cases["timeout"]["executionReason"] == "timed_out", "timeout outcome")
    database = sqlite3.connect(f"file:{evidence / 'final-state.sqlite3'}?mode=ro&immutable=1",
                               uri=True)
    database.row_factory = sqlite3.Row
    checks.require(database.execute("pragma integrity_check").fetchone()[0] == "ok", "integrity")
    checks.require(database.execute("pragma foreign_key_check").fetchall() == [], "foreign keys")
    for name, case in cases.items():
        identity = case["identity"]
        checks.require(case["checkpoint"] == "cleanup-complete", f"{name} cleanup complete")
        checks.require(case["privateDiskState"] == "deleted" and not case["privateDiskExists"]
                       and not os.path.exists(case["privateDiskPath"]), f"{name} private disk gone")
        checks.require(case["readOnlyBefore"] == case["readOnlyAfter"], f"{name} RO share unchanged")
        ro = Path(case["readOnlyPath"])
        checks.require(sorted(os.listdir(ro)) == ["input.txt"]
                       and (ro / "input.txt").read_text() == "source bytes\n",
                       f"{name} RO host bytes")
        rw = case["readWriteAfter"]
        checks.require(set(rw) == RW_NAMES and set(os.listdir(case["readWritePath"]))
                       == RW_NAMES - {"."}, f"{name} RW share exactly the guest output")
        out = Path(case["readWritePath"])
        checks.require((out / "copied.txt").read_text() == "source bytes\n"
                       and (out / "marker.txt").read_text() == case["marker"] + "\n",
                       f"{name} RW data retained")
        targets = {k: v["linkTarget"] for k, v in rw.items() if v["type"] == "link"}
        checks.require(targets == {
            "victim-link": case["victimPath"], "private-disk-link": case["privateDiskPath"],
            "relative-link": "../victim.txt", "root-link": "/"}, f"{name} links retained as links")
        for link in targets:
            checks.require(os.path.islink(out / link), f"{name} {link} still a symlink")
        checks.require(case["victimBefore"] == case["victimAfter"]
                       and Path(case["victimPath"]).read_text().startswith("victim-"),
                       f"{name} victim unchanged")
        checks.require(case["volumeState"] == "ready" and case["volumeAttachments"] == 0
                       and case["volumeLiveLeases"] == 0, f"{name} named volume released")
        volume_marker = (evidence / f"volume-{name}.txt").read_text().strip()
        checks.require(volume_marker == case["marker"], f"{name} volume ext4 holds marker")
        run = evidence / "runs" / identity["runID"]
        kinds = [json.loads(line)["kind"] for line in (run / "events.jsonl").read_text().splitlines()]
        checks.require(kinds.count("starting") == 1 and "stopped" in kinds,
                       f"{name} journal retained")
        checks.require((run / "serial.log").stat().st_size > 0, f"{name} serial retained")
        row = database.execute("select state,error_code from operations where id=?",
                               (identity["operationID"],)).fetchone()
        checks.require(row is not None and row["state"] == case["operationState"],
                       f"{name} operation row retained")
        checks.require(database.execute("select count(*) from executions where id=?",
                                        (identity["executionID"],)).fetchone()[0] == 1,
                       f"{name} execution row retained")
        for table in ("leases", "reservations"):
            live = database.execute(
                f"select count(*) from {table} where run_id=? and released_at is null",
                (identity["runID"],)).fetchone()[0]
            checks.require(live == 0, f"{name} {table} released")
        checks.require(database.execute("select count(*) from disk_attachments where vm_id=?",
                                        (identity["vmID"],)).fetchone()[0] == 0,
                       f"{name} attachments released")
        checks.require(database.execute(
            "select state from cleanup_intents where vm_id=?", (identity["vmID"],)
        ).fetchone()[0] == "done", f"{name} cleanup intent done")
    print(f"W03C2C3E validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
