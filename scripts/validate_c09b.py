#!/usr/bin/env python3
import json
import os
import sqlite3
import stat
import sys
from pathlib import Path


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_c09b.py EVIDENCE REPOSITORY")
    evidence = Path(sys.argv[1])
    repository = Path(sys.argv[2])
    checks: list[str] = []

    def require(condition: bool, label: str) -> None:
        if not condition:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    report = json.loads((evidence / "suite-report.json").read_text())
    require(report["launchesBeforeRecovery"] == 3, "three authorized launches attempted")
    require(
        report["launchesAfterRecovery"] == report["launchesBeforeRecovery"],
        "recovery never launches")
    require(report["states"] == {
        "healthy": "Running", "lost": "Failed",
        "uncertain": "TerminationUnknown"}, "fixture final states")
    require(report["reservationBytes"] == {
        "healthy": 210, "lost": 0, "uncertain": 210},
        "only confirmed termination releases reservations")
    require(report["startOperationStates"] == {
        "healthy": "succeeded", "lost": "succeeded", "uncertain": "failed"},
        "start operation terminal states")
    require(all(item["error"] is None for item in report["recovery"]),
            "recovery outcomes recorded without fixture errors")

    database = evidence / "state" / "state.sqlite3"
    mode = stat.S_IMODE(os.stat(database).st_mode)
    require(mode == 0o600, "database is owner-only")
    connection = sqlite3.connect(database)
    connection.row_factory = sqlite3.Row
    try:
        require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                "SQLite integrity check")
        require(connection.execute("pragma foreign_key_check").fetchall() == [],
                "SQLite foreign keys")
        columns = {row[1] for row in connection.execute("pragma table_info(vms)")}
        require("desired_state" not in columns, "no desired-state reboot loop")
        states = {row["id"]: row["observed_state"] for row in connection.execute(
            "select id,observed_state from vms")}
        require(states == report["states"], "report matches durable VM states")
        runs = {row["vm_id"]: row for row in connection.execute(
            """select vm_id,owner_pid,owner_start_identity,termination_confirmed_at,
                      termination_evidence,last_ingested_sequence
                 from runs""")}
        require(runs["healthy"]["owner_pid"] == 8000 and
                runs["healthy"]["owner_start_identity"] == "8000:1",
                "healthy process observation bound")
        require(runs["lost"]["owner_pid"] == 8002 and
                runs["lost"]["owner_start_identity"] == "8002:1",
                "lost process observation retained")
        require(runs["uncertain"]["owner_pid"] is None and
                runs["uncertain"]["owner_start_identity"] is None,
                "unknown launch does not invent process observation")
        require(runs["lost"]["termination_confirmed_at"] is not None and
                runs["lost"]["termination_evidence"] is not None,
                "lost worker has canonical termination evidence")
        require(runs["healthy"]["termination_confirmed_at"] is None and
                runs["uncertain"]["termination_confirmed_at"] is None,
                "live and uncertain runs remain unterminated")
        require(runs["healthy"]["last_ingested_sequence"] == 2 and
                runs["lost"]["last_ingested_sequence"] == 2 and
                runs["uncertain"]["last_ingested_sequence"] == 0,
                "journal high-water values")
        live = {row["vm_id"]: row["live"] for row in connection.execute(
            """select vm_id,sum(case when released_at is null then bytes else 0 end) live
                 from reservations group by vm_id""")}
        require(live == report["reservationBytes"],
                "direct reservation query matches report")
        reconcile = connection.execute(
            "select state,checkpoint from operations where kind='reconcile'").fetchall()
        require(len(reconcile) == 1 and reconcile[0]["state"] == "failed" and
                reconcile[0]["checkpoint"] == "termination-confirmed",
                "confirmed absence uses durable reconciliation operation")
        event_counts = {row["run_id"]: row["count"] for row in connection.execute(
            "select run_id,count(*) count from worker_events group by run_id")}
        require(event_counts == {"run-healthy": 2, "run-lost": 2},
                "only authenticated journal prefixes ingested")
        persisted = "\n".join(
            value for row in connection.execute(
                "select normalized_json from vm_specs") for value in row)
        require("reconnectSecret" not in persisted and "control.token" not in persisted,
                "no reconnect credential persisted in specs")
    finally:
        connection.close()

    swift_output = (evidence / "swift-test.txt").read_text()
    require("Test run with" in swift_output and "tests" in swift_output and
            "passed" in swift_output, "full Swift package suite passed")
    require((evidence / "suite.stderr").read_text() == "", "fixture stderr empty")
    task = (repository / "docs/tasks/C09B.md").read_text()
    require("Design gate: Passed" in task, "C09B design gate recorded")
    require((repository / "docs/contracts/state.sql").read_bytes() ==
            (repository / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes(),
            "frozen schema copies match")

    print(json.dumps({"status": "pass", "checks": len(checks), "details": checks}, indent=2))


if __name__ == "__main__":
    main()
