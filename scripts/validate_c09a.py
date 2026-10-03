#!/usr/bin/env python3
import json
import sqlite3
import sys
from pathlib import Path


def main() -> int:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_c09a.py EVIDENCE REPO")
    evidence = Path(sys.argv[1])
    repo = Path(sys.argv[2])
    report = json.loads((evidence / "suite-report.json").read_text())
    database = evidence / "state" / "state.sqlite3"
    checks = []

    def require(condition, message):
        if not condition:
            raise AssertionError(message)
        checks.append(message)

    require(report["schemaVersion"] == 1, "fixture observed schema version 1")
    require(report["persistentState"] == "Stopped", "persistent VM stopped")
    require(report["persistentGeneration"] == 2, "spec advanced exactly one generation")
    require(report["retainedDuringUncertainty"], "uncertainty retained reservations")
    require(report["releasedAfterEvidence"], "evidence released reservations")
    require(report["wrongOwnerRejected"], "wrong owner identity rejected")
    require(report["inventoryOwnerInstanceID"] == "worker-identity", "inventory binds worker")
    require(report["inventoryOwnerPID"] == 9876, "inventory exposes observed PID")
    require(report["inventoryOwnerStartIdentity"] == "pid-start-42", "inventory exposes PID start identity")
    require(report["jobState"] == "Deleted", "failed disposable job deleted")
    require(report["jobCleanupState"] == "done", "job cleanup completed")
    require(report["activeVMIDs"] == ["persistent"], "default list excludes tombstones")
    require(report["allVMIDs"] == ["persistent", "failed-job"], "full list is stable")

    connection = sqlite3.connect(database)
    connection.row_factory = sqlite3.Row
    require(connection.execute("pragma user_version").fetchone()[0] == 1, "database schema remains frozen v1")
    columns = [row[1] for row in connection.execute("pragma table_info(vms)")]
    require("desired_state" not in columns, "database has no desired-state column")
    require(report["desiredStateColumnAbsent"], "fixture declares imperative model")

    vms = {row["id"]: row for row in connection.execute(
        "select id,mode,current_spec_generation,observed_state,deleted_at from vms")}
    require(vms["persistent"]["observed_state"] == "Stopped", "SQLite persistent state is Stopped")
    require(vms["persistent"]["current_spec_generation"] == 2, "SQLite current spec is generation 2")
    require(vms["persistent"]["deleted_at"] is None, "persistent VM has no deletion tombstone")
    require(vms["failed-job"]["observed_state"] == "Deleted", "SQLite job state is Deleted")
    require(vms["failed-job"]["deleted_at"] is not None, "job deletion time retained")

    specs = list(connection.execute(
        "select generation,image_digest,runtime_digest,profile_id from vm_specs where vm_id='persistent' order by generation"))
    require(len(specs) == 2, "SQLite retains exactly two immutable specs")
    require([row["generation"] for row in specs] == [1, 2], "spec generations are contiguous")
    require(len({row["image_digest"] for row in specs}) == 1, "base image identity preserved")
    require(len({row["runtime_digest"] for row in specs}) == 1, "runtime identity preserved")
    require(len({row["profile_id"] for row in specs}) == 1, "profile identity preserved")

    run = connection.execute(
        "select owner_instance_id,owner_pid,owner_start_identity,boot_spec_generation,"
        "applied_network_spec_generation,termination_confirmed_at,termination_evidence "
        "from runs where id='run-persistent'").fetchone()
    require(run["owner_instance_id"] == "worker-identity", "run owner instance retained")
    require(run["owner_pid"] == 9876 and run["owner_start_identity"] == "pid-start-42", "PID observation paired with start identity")
    require(run["boot_spec_generation"] == 2 == run["applied_network_spec_generation"], "boot and network use one spec generation")
    require(run["termination_confirmed_at"] is not None, "termination time stored")
    require(json.loads(run["termination_evidence"])["source"] == "worker", "positive worker evidence stored")
    require(connection.execute(
        "select count(*) from reservations where run_id='run-persistent' and released_at is null").fetchone()[0] == 0,
        "no run reservation released before confirmation remains live")

    operations = {row["id"]: row for row in connection.execute(
        "select id,state,checkpoint,error_code from operations")}
    require(operations["start-persistent"]["state"] == "succeeded", "start completed only at ready")
    require(operations["stop-uncertain"]["state"] == "failed", "uncertain stop is failed")
    require(operations["stop-uncertain"]["checkpoint"] == "termination-unknown", "uncertainty checkpoint retained")
    require(operations["stop-confirmed"]["state"] == "succeeded", "confirmed stop succeeded")
    require(operations["create-failed-job"]["state"] == "failed", "job creation failure retained")
    require(operations["remove-failed-job"]["state"] == "succeeded", "job removal completed")
    cleanup = connection.execute(
        "select state,checkpoint from cleanup_intents where vm_id='failed-job'").fetchone()
    require(cleanup["state"] == "done" and cleanup["checkpoint"] == "deleted", "cleanup tombstone is complete")
    require(connection.execute(
        "select count(*) from runs where termination_confirmed_at is null").fetchone()[0] == 0,
        "recovery inventory has no false live owner after confirmation")
    require(connection.execute("pragma integrity_check").fetchone()[0] == "ok", "SQLite integrity check passes")
    require(not list(connection.execute("pragma foreign_key_check")), "SQLite foreign keys are valid")
    connection.close()

    contract = (repo / "docs/contracts/state.sql").read_bytes()
    bundled = (repo / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes()
    require(contract == bundled, "bundled schema is byte-identical to frozen contract")
    task = (repo / "docs/tasks/C09A.md").read_text()
    require("Status:" in task and "Design gate: Passed" in task, "task record has passed design gate")

    print(f"C09A validation passed: {len(checks)} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
