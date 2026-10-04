#!/usr/bin/env python3
import json
import sqlite3
import subprocess
import sys
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W03C2C2B2A validation failed: {message}")


def load_json(path):
    return json.loads(Path(path).read_text())


def one(connection, query, parameters=()):
    row = connection.execute(query, parameters).fetchone()
    return None if row is None else tuple(row)


def inspect_volume(binary, path):
    return json.loads(subprocess.check_output(
        [str(binary), "inspect-volume", str(path)], text=True))


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03c2c2b2a.py EVIDENCE FIXTURE")
    evidence = Path(sys.argv[1]).resolve()
    binary = Path(sys.argv[2]).resolve()
    report = load_json(evidence / "hardware" / "report.json")
    checks = Checks()
    checks.require(report["schemaVersion"] == CURRENT_SCHEMA, "schema version")
    checks.require(binary.is_file(), "signed fixture missing")
    database = Path(report["stateDatabasePath"])
    checks.require(database.is_file(), "state database missing")
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)

    identities = []
    volume_ids = []
    for profile in ("lean", "full"):
        case = report[profile]
        checks.require(case["profile"] == profile, f"{profile} profile")
        identities.extend([
            case["operationID"], case["vmID"], case["runID"],
            case["executionID"], case["privateDiskID"],
        ])
        checks.require(case["operationState"] == "succeeded", f"{profile} operation")
        checks.require(case["checkpoint"] == "cleanup-complete", f"{profile} checkpoint")
        checks.require(case["vmState"] == "Deleted", f"{profile} VM cleanup")
        checks.require(case["cleanupState"] == "done", f"{profile} cleanup intent")
        checks.require(case["executionState"] == "completed", f"{profile} execution state")
        checks.require(case["executionReason"] == "exited", f"{profile} execution reason")
        checks.require(case["executionExitCode"] == 0, f"{profile} execution exit")
        checks.require(case["terminationConfirmed"], f"{profile} termination")
        checks.require(case["privateDiskState"] == "deleted", f"{profile} private disk row")
        checks.require(case["privateDiskAbsent"], f"{profile} private disk file")
        checks.require(case["launchPlanSchemaVersion"] == 3, f"{profile} plan schema")
        checks.require(all(case[key] for key in (
            "createOperationRetained", "startOperationRetained",
            "executionOperationRetained", "jobOperationRetained",
        )), f"{profile} history retention")

        result = json.loads(case["resultJSON"])
        checks.require(result["vmId"] == case["vmID"], f"{profile} result VM")
        checks.require(result["runId"] == case["runID"], f"{profile} result run")
        checks.require(result["executionId"] == case["executionID"],
                       f"{profile} result execution")
        checks.require(result["infrastructureState"] == "completed",
                       f"{profile} result infrastructure")

        plan = load_json(case["planPath"])
        checks.require(plan["schemaVersion"] == 3, f"{profile} raw plan schema")
        checks.require(plan["profile"] == profile, f"{profile} raw plan profile")
        plan_volumes = {item["destination"]: item for item in plan["volumeFilesystems"]}
        checks.require(set(plan_volumes) == {"/rw", "/ro"}, f"{profile} destinations")
        checks.require(Path(case["bootstrapPath"]).is_file(), f"{profile} bootstrap")
        events = [json.loads(line) for line in Path(case["journalPath"]).read_text().splitlines()]
        kinds = [event["kind"] for event in events]
        checks.require(kinds[0] == "starting" and "ready" in kinds,
                       f"{profile} ready journal")
        checks.require("execution-result" in kinds and kinds[-1] == "stopped",
                       f"{profile} terminal journal")
        checks.require(Path(case["serialPath"]).stat().st_size > 0, f"{profile} serial")

        by_destination = {volume["destination"]: volume for volume in case["volumes"]}
        checks.require(set(by_destination) == {"/rw", "/ro"}, f"{profile} report volumes")
        for destination, read_only in (("/rw", False), ("/ro", True)):
            volume = by_destination[destination]
            volume_ids.append(volume["diskID"])
            identities.append(volume["diskID"])
            planned = plan_volumes[destination]
            checks.require(volume["readOnly"] is read_only,
                           f"{profile} {destination} report mode")
            checks.require(planned["readOnly"] is read_only,
                           f"{profile} {destination} plan mode")
            checks.require(planned["path"] == volume["path"],
                           f"{profile} {destination} plan path")
            checks.require(planned["identity"] == volume["planIdentity"],
                           f"{profile} {destination} plan identity")
            checks.require(volume["state"] == "ready" and volume["exists"],
                           f"{profile} {destination} retained")
            checks.require(volume["attachments"] == 0 and volume["liveLeases"] == 0,
                           f"{profile} {destination} ownership released")
            disk_row = one(connection,
                "select name,state,file_identity,capacity_bytes from disks where id=?",
                (volume["diskID"],))
            checks.require(disk_row == (
                volume["name"], "ready", volume["fileIdentity"], 128 * 1_048_576),
                f"{profile} {destination} raw disk row")

        writable = inspect_volume(binary, by_destination["/rw"]["path"])
        read_only = inspect_volume(binary, by_destination["/ro"]["path"])
        checks.require(writable["result"] == f"koala-{profile}-volume-success",
                       f"{profile} independent writable ext4 marker")
        checks.require(isinstance(writable["readOnlyWriteStatus"], int)
                       and writable["readOnlyWriteStatus"] != 0,
                       f"{profile} independent denied-write status")
        checks.require(read_only.get("result") is None
                       and read_only.get("readOnlyWriteStatus") is None,
                       f"{profile} independent read-only ext4 unchanged")

        intent = one(connection, """
            select state,checkpoint,vm_id,run_id,execution_id,writable_disk_id
            from job_intents where operation_id=?
        """, (case["operationID"],))
        checks.require(intent == (
            "done", "cleanup-complete", case["vmID"], case["runID"],
            case["executionID"], case["privateDiskID"]), f"{profile} raw job intent")
        checks.require(one(connection,
            "select observed_state,deleted_at from vms where id=?", (case["vmID"],))[0]
            == "Deleted", f"{profile} raw VM")
        checks.require(one(connection,
            "select state,reason,exit_code from executions where id=?",
            (case["executionID"],)) == ("completed", "exited", 0),
            f"{profile} raw execution")
        checks.require(one(connection,
            "select termination_confirmed_at from runs where id=?",
            (case["runID"],))[0] is not None, f"{profile} raw termination")
        checks.require(one(connection,
            "select state,checkpoint from cleanup_intents where vm_id=?",
            (case["vmID"],)) == ("done", "deleted"), f"{profile} raw cleanup")
        checks.require(one(connection,
            "select state from disks where id=?", (case["privateDiskID"],))
            == ("deleted",), f"{profile} raw private disk")

    checks.require(len(identities) == len(set(identities)), "durable identities not unique")
    placeholders = ",".join("?" for _ in volume_ids)
    checks.require(one(connection,
        f"select count(*) from disk_attachments where disk_id in ({placeholders})",
        volume_ids) == (0,), "raw volume attachments remain")
    checks.require(one(connection,
        f"select count(*) from leases where disk_id in ({placeholders}) and released_at is null",
        volume_ids) == (0,), "raw live volume leases remain")
    connection.close()
    print(f"W03C2C2B2A validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
