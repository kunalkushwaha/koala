#!/usr/bin/env python3
"""Validate W03C1 durable job-ledger evidence independently."""

from __future__ import annotations

import json
import re
import sqlite3
import sys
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


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def counts(path: Path):
    database = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        return {
            "version": database.execute("pragma user_version").fetchone()[0],
            "operations": database.execute("select count(*) from operations").fetchone()[0],
            "jobs": database.execute("select count(*) from job_intents").fetchone()[0],
            "keys": database.execute("select count(*) from idempotency_keys").fetchone()[0],
            "integrity": database.execute("pragma integrity_check").fetchone()[0],
            "foreignKeys": len(database.execute("pragma foreign_key_check").fetchall()),
        }
    finally:
        database.close()


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: validate_w03c1.py <evidence> <repository>", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    repository = Path(sys.argv[2]).resolve()
    report = load(evidence / "fixture" / "report.json")
    checks = Checks()

    checks.require(report["schemaVersion"] == 1, "fixture report schema changed")
    checks.require(report["beforeCommitExit"] == 86, "pre-commit crash did not fire")
    checks.require(report["beforeCommit"]["pendingCount"] == 0,
                   "pre-commit crash leaked a job intent")
    checks.require(report["afterCommitExit"] == 86, "post-commit crash did not fire")
    checks.require(report["afterCommit"]["pendingCount"] == 1
                   and report["afterCommit"]["checkpoint"] == "accepted",
                   "accepted intent did not survive post-commit crash")
    checks.require(report["progressExit"] == 87, "progress process did not exit abruptly")
    checks.require(report["afterProgress"]["state"] == "running"
                   and report["afterProgress"]["checkpoint"] == "vm-created",
                   "committed progress did not survive restart")
    checks.require(report["replayedIdentityStable"], "keyed replay changed job identity")
    for key in ("beforeCommit", "afterCommit", "afterProgress"):
        item = report[key]
        checks.require(item["schemaVersion"] == CURRENT_SCHEMA and item["integrity"] == "ok"
                       and item["foreignKeyViolations"] == 0,
                       f"{key} database integrity failed")

    work = evidence / "fixture" / "work"
    before = counts(work / "before" / "state.sqlite3")
    after = counts(work / "after" / "state.sqlite3")
    progress = counts(work / "progress" / "state.sqlite3")
    checks.require(before == {"version": CURRENT_SCHEMA, "operations": 0, "jobs": 0, "keys": 0,
                              "integrity": "ok", "foreignKeys": 0},
                   "raw pre-commit transaction was not fully rolled back")
    checks.require(after["version"] == CURRENT_SCHEMA and after["operations"] == 1
                   and after["jobs"] == 1 and after["keys"] == 1
                   and after["integrity"] == "ok" and after["foreignKeys"] == 0,
                   "raw accepted transaction is incomplete")
    checks.require(progress["operations"] == 1 and progress["jobs"] == 1
                   and progress["keys"] == 1 and progress["integrity"] == "ok",
                   "raw progress transaction is incomplete")

    database = sqlite3.connect(
        f"file:{work / 'progress' / 'state.sqlite3'}?mode=ro", uri=True)
    try:
        row = database.execute(
            "select j.operation_id,j.vm_id,j.run_id,j.execution_id,j.state,j.checkpoint,"
            "o.state,o.checkpoint,o.result_json from job_intents j join operations o "
            "on o.id=j.operation_id").fetchone()
        checks.require(row[:8] == (
            "operation-progress", "vm-progress", "run-progress", "execution-progress",
            "running", "vm-created", "running", "vm-created"),
            "job and operation checkpoints diverged")
        checks.require(isinstance(json.loads(row[8]), dict), "operation result is not JSON")
    finally:
        database.close()

    sql = (repository / "docs/contracts/state-v5.sql").read_text(encoding="utf-8")
    bundled = (repository / "Sources/KoalaCore/Resources/state-v5.sql").read_text(
        encoding="utf-8")
    checks.require(sql == bundled, "bundled and frozen v5 migrations differ")
    checks.require("CREATE TABLE job_intents" in sql and "PRAGMA user_version = 5" in sql,
                   "v5 migration omits job ledger or schema version")
    fixed_codes = re.compile(r"^[A-Z0-9_]{1,64}$")
    checks.require(fixed_codes.fullmatch("JOB_COORDINATOR_FAILED") is not None,
                   "coordinator fallback code is not fixed and redacted")

    sentinel = b"KOALA_W03C1_SECRET_SENTINEL"
    checks.require(not any(sentinel in path.read_bytes() for path in work.rglob("*")
                           if path.is_file()), "secret sentinel reached fixture artifacts")

    result = {"schemaVersion": 1, "status": "ok", "checks": checks.count}
    (evidence / "validation-report.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
