#!/usr/bin/env python3
"""Independently validate W03C2B backend composition evidence."""

from __future__ import annotations

import json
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


def database(root: Path) -> sqlite3.Connection:
    value = sqlite3.connect(f"file:{root / 'state.sqlite3'}?mode=ro", uri=True)
    value.row_factory = sqlite3.Row
    return value


def validate_store(root: Path, report: dict, checks: Checks):
    db = database(root)
    try:
        checks.require(db.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                       f"{root.name} schema changed")
        checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok"
                       and not db.execute("pragma foreign_key_check").fetchall(),
                       f"{root.name} database integrity failed")
        identity = db.execute(
            "select operation_id,vm_id,run_id,execution_id,state,checkpoint "
            "from job_intents").fetchone()
        checks.require(identity is not None
                       and identity["operation_id"] == report["operationID"]
                       and identity["vm_id"] == report["vmID"]
                       and identity["run_id"] == report["runID"]
                       and identity["execution_id"] == report["executionID"],
                       f"{root.name} accepted identity changed")
        return db, identity
    except Exception:
        db.close()
        raise


def lines(root: Path) -> list[str]:
    path = root / "components.log"
    return path.read_text().splitlines() if path.exists() else []


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_w03c2b.py <evidence>", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    fixture = evidence / "fixture"
    report = json.loads((fixture / "report.json").read_text())
    checks = Checks()
    checks.require(report["schemaVersion"] == 1, "report schema changed")

    replay_checkpoints = (
        "accepted", "artifacts-ready", "preparation-admitted", "vm-created",
        "storage-ready", "execution-active", "termination-confirmed",
        "cleanup-complete",
    )
    checks.require(
        set(report["stageReplays"]) == set(replay_checkpoints),
        "stage replay matrix changed")
    for checkpoint in replay_checkpoints:
        item = report["stageReplays"][checkpoint]
        checks.require(
            (item["outcome"], item["checkpoint"],
             item["infrastructureState"], item.get("errorCode"))
            == ("succeeded", "cleanup-complete", "completed", None),
            f"{checkpoint} replay did not converge")
        root = fixture / f"stage-replay-{checkpoint}"
        db, _ = validate_store(root, item, checks)
        try:
            counts = db.execute(
                "select (select count(*) from vms),(select count(*) from disks),"
                "(select count(*) from runs),(select count(*) from executions)"
            ).fetchone()
            checks.require(tuple(counts) == (1, 1, 1, 1),
                           f"{checkpoint} replay duplicated durable identity")
            lifecycle = db.execute(
                "select v.observed_state,c.state,c.checkpoint from vms v "
                "join cleanup_intents c on c.vm_id=v.id where v.id=?",
                (item["vmID"],)).fetchone()
            checks.require(tuple(lifecycle) == ("Deleted", "done", "deleted"),
                           f"{checkpoint} replay did not finish cleanup")
            journal = lines(root)
            for stage in ("vm", "storage", "execution", "termination", "cleanup"):
                checks.require(
                    sum(value.startswith(f"effect {stage} ") for value in journal) == 1,
                    f"{checkpoint} replay duplicated {stage} effect")
        finally:
            db.close()

    expected = {
        "success": ("succeeded", "cleanup-complete", "completed", None),
        "replay": ("retry", "execution-active", "running", "JOB_RUNNING"),
        "definiteFailure": (
            "failed", "cleanup-complete", "failed", "STORAGE_PREPARATION_FAILED"),
        "uncertainty": (
            "retry", "termination-uncertain", "termination-uncertain",
            "LAUNCH_OUTCOME_UNKNOWN"),
        "cleanupRetry": ("succeeded", "cleanup-complete", "completed", None),
        "cancellation": ("cancelled", "cleanup-complete", "cancelled", None),
    }
    directories = {
        "success": "success", "replay": "replay",
        "definiteFailure": "definite-failure", "uncertainty": "uncertainty",
        "cleanupRetry": "cleanup-retry", "cancellation": "cancellation",
    }
    for name, values in expected.items():
        item = report[name]
        checks.require(
            (item["outcome"], item["checkpoint"], item["infrastructureState"],
             item.get("errorCode")) == values,
            f"{name} public outcome changed")
        db, intent = validate_store(fixture / directories[name], item, checks)
        try:
            if name in {"success", "definiteFailure", "cleanupRetry"}:
                vm = db.execute(
                    "select observed_state from vms where id=?", (item["vmID"],)
                ).fetchone()
                cleanup = db.execute(
                    "select state,checkpoint from cleanup_intents where vm_id=?",
                    (item["vmID"],)).fetchone()
                checks.require(vm is not None and vm[0] == "Deleted"
                               and cleanup is not None
                               and tuple(cleanup) == ("done", "deleted"),
                               f"{name} did not durably clean")
            if name == "success":
                counts = db.execute(
                    "select (select count(*) from vms),(select count(*) from disks),"
                    "(select count(*) from runs),(select count(*) from executions)"
                ).fetchone()
                checks.require(tuple(counts) == (1, 1, 1, 1),
                               "success identity rows are not unique")
                terminal = db.execute(
                    "select e.state,e.reason,r.termination_confirmed_at is not null "
                    "from executions e join runs r on r.id=e.run_id"
                ).fetchone()
                checks.require(tuple(terminal) == ("completed", "exited", 1),
                               "success execution/termination evidence changed")
            elif name == "replay":
                counts = db.execute(
                    "select (select count(*) from vms),(select count(*) from disks),"
                    "(select count(*) from runs),(select count(*) from executions)"
                ).fetchone()
                checks.require(tuple(counts) == (1, 1, 1, 1),
                               "replay duplicated durable identities")
                log = lines(fixture / directories[name])
                for stage in ("vm", "storage", "execution"):
                    checks.require(
                        sum(value.startswith(f"effect {stage} ") for value in log) == 1,
                        f"replay duplicated {stage} side effect")
            elif name == "definiteFailure":
                checks.require(db.execute("select count(*) from runs").fetchone()[0] == 0
                               and db.execute(
                                   "select count(*) from executions").fetchone()[0] == 0,
                               "definite pre-run failure dispatched execution")
            elif name == "uncertainty":
                retained = db.execute(
                    "select v.observed_state,c.state,d.state from vms v "
                    "join cleanup_intents c on c.vm_id=v.id "
                    "join disks d on d.vm_id=v.id"
                ).fetchone()
                checks.require(tuple(retained) == ("Stopped", "armed", "ready"),
                               "uncertainty did not retain ownership")
                checks.require(not any(value.startswith("call cleanup") for value in lines(
                    fixture / directories[name])),
                    "uncertainty reached cleanup")
            elif name == "cleanupRetry":
                log = lines(fixture / directories[name])
                checks.require(sum(value == "call cleanup" for value in log) == 2,
                               "cleanup retry did not replay cleanup")
                checks.require(sum(value.startswith("effect cleanup ") for value in log) == 1,
                               "cleanup retry duplicated deletion")
            elif name == "cancellation":
                checks.require(db.execute("select count(*) from vms").fetchone()[0] == 0
                               and db.execute("select count(*) from disks").fetchone()[0] == 0,
                               "pre-creation cancellation materialized resources")
                checks.require(lines(fixture / directories[name]).count("call cancel") == 1,
                               "cancellation was not delivered once")
        finally:
            db.close()

    result = {"schemaVersion": 1, "status": "ok", "checks": checks.count}
    (evidence / "validation-report.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
