#!/usr/bin/env python3
"""Validate W03C2A primary identity handoff evidence independently."""

from __future__ import annotations

import hashlib
import json
import sqlite3
import sys
import uuid
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition:
            raise AssertionError(message)


def stable_uuid(value: str) -> str:
    raw = bytearray(hashlib.sha256(value.encode()).digest()[:16])
    raw[6] = (raw[6] & 0x0F) | 0x50
    raw[8] = (raw[8] & 0x3F) | 0x80
    return str(uuid.UUID(bytes=bytes(raw)))


def open_database(path: Path) -> sqlite3.Connection:
    database = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    database.row_factory = sqlite3.Row
    return database


def validate_database(database: sqlite3.Connection, checks: Checks, label: str):
    checks.require(database.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                   f"{label} schema is not v5")
    checks.require(database.execute("pragma integrity_check").fetchone()[0] == "ok"
                   and not database.execute("pragma foreign_key_check").fetchall(),
                   f"{label} database integrity failed")


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_w03c2a.py <evidence>", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    report = json.loads((evidence / "fixture/report.json").read_text())
    checks = Checks()
    checks.require(report["schemaVersion"] == 1, "fixture report schema changed")

    accepted = report["accepted"]
    checks.require(accepted["starts"] == 1 and accepted["queries"] == 0,
                   "accepted replay dispatched the worker more than once")
    checks.require(accepted["executionState"] == "completed"
                   and accepted["jobState"] == "done",
                   "accepted terminal evidence is incomplete")
    database = open_database(evidence / "fixture/accepted/state.sqlite3")
    try:
        validate_database(database, checks, "accepted")
        row = database.execute(
            "select j.operation_id outer_operation,j.vm_id,j.run_id,j.execution_id,"
            "j.execution_operation_id,j.state job_state,e.id actual_execution,"
            "e.operation_id actual_execution_operation,e.state execution_state,"
            "o.state operation_state "
            "from job_intents j join executions e on e.run_id=j.run_id "
            "join operations o on o.id=e.operation_id").fetchone()
        checks.require(row is not None, "accepted identity join is absent")
        checks.require(row["outer_operation"] == accepted["operationID"]
                       and row["vm_id"] == accepted["vmID"]
                       and row["run_id"] == accepted["runID"],
                       "accepted outer identity changed")
        checks.require(row["execution_id"] == row["actual_execution"]
                       == accepted["executionID"],
                       "accepted execution ID was not handed off")
        checks.require(row["execution_operation_id"] == row["actual_execution_operation"]
                       == accepted["executionOperationID"],
                       "accepted execution operation ID was not handed off")
        checks.require(row["job_state"] == "done"
                       and row["execution_state"] == "completed"
                       and row["operation_state"] == "succeeded",
                       "accepted terminal states diverged")
    finally:
        database.close()

    conflict = report["conflict"]
    checks.require(conflict["conflictRejected"] is True
                   and conflict["starts"] == conflict["queries"] == 0,
                   "conflicting execution reached the worker")
    database = open_database(evidence / "fixture/conflict/state.sqlite3")
    try:
        validate_database(database, checks, "conflict")
        row = database.execute(
            "select j.execution_id accepted_execution,"
            "j.execution_operation_id accepted_operation,e.id actual_execution,"
            "e.operation_id actual_operation,e.state from job_intents j "
            "join executions e on e.run_id=j.run_id").fetchone()
        checks.require(row is not None and row["accepted_execution"] != row["actual_execution"]
                       and row["accepted_operation"] != row["actual_operation"],
                       "conflict fixture did not contain distinct identities")
        checks.require(row["actual_execution"] == conflict["executionID"]
                       and row["actual_operation"] == conflict["executionOperationID"]
                       and row["state"] == "pending",
                       "conflicting row changed during rejection")
    finally:
        database.close()

    legacy = report["legacy"]
    checks.require(legacy["starts"] == 1 and legacy["queries"] == 0,
                   "legacy primary dispatch count changed")
    checks.require(legacy["executionID"] == stable_uuid(
        f"primary-execution:{legacy['runID']}"), "legacy execution ID changed")
    checks.require(legacy["executionOperationID"] == stable_uuid(
        f"primary-operation:{legacy['runID']}"), "legacy operation ID changed")
    database = open_database(evidence / "fixture/legacy/state.sqlite3")
    try:
        validate_database(database, checks, "legacy")
        checks.require(database.execute("select count(*) from job_intents").fetchone()[0] == 0,
                       "legacy run unexpectedly acquired a job intent")
        row = database.execute(
            "select id,operation_id,state from executions where run_id=?",
            (legacy["runID"],)).fetchone()
        checks.require(row is not None and row["id"] == legacy["executionID"]
                       and row["operation_id"] == legacy["executionOperationID"]
                       and row["state"] == "completed",
                       "legacy SQLite identity or state changed")
    finally:
        database.close()

    result = {"schemaVersion": 1, "status": "ok", "checks": checks.count}
    (evidence / "validation-report.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
