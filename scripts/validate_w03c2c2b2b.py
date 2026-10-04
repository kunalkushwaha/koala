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
            raise SystemExit(f"W03C2C2B2B validation failed: {message}")


EXPECTED = {
    "nonzero": {
        "operation": "succeeded", "error": None, "execution": "completed",
        "reason": "exited", "exit": 23, "signal": None,
        "infrastructure": "completed",
    },
    "signal": {
        "operation": "succeeded", "error": None, "execution": "completed",
        "reason": "signaled", "exit": None, "signal": 15,
        "infrastructure": "completed",
    },
    "start-failure": {
        "operation": "failed", "error": "EXEC_START_FAILED", "execution": "failed",
        "reason": "start_failed", "exit": None, "signal": None,
        "infrastructure": "failed",
    },
    "deadline": {
        "operation": "failed", "error": "EXECUTION_TIMED_OUT", "execution": "failed",
        "reason": "timed_out", "exit": None, "signal": (None, 15),
        "infrastructure": "failed", "enforcement": "timed_out",
    },
    "cancellation": {
        "operation": "cancelled", "error": None, "execution": "failed",
        "reason": "cancelled", "exit": None, "signal": (None, 15),
        "infrastructure": "cancelled", "enforcement": "cancelled",
    },
}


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
        raise SystemExit("usage: validate_w03c2c2b2b.py EVIDENCE FIXTURE")
    evidence = Path(sys.argv[1]).resolve()
    binary = Path(sys.argv[2]).resolve()
    hardware = evidence if (evidence / "report.json").is_file() else evidence / "hardware"
    report = load_json(hardware / "report.json")
    checks = Checks()
    checks.require(report["schemaVersion"] == CURRENT_SCHEMA, "schema version")
    checks.require(binary.is_file(), "signed fixture missing")
    checks.require(len(report["cases"]) == 10, "case count")
    keys = {(case["profile"], case["scenario"]) for case in report["cases"]}
    checks.require(keys == {
        (profile, scenario) for profile in ("lean", "full") for scenario in EXPECTED
    }, "profile/scenario matrix")
    database = Path(report["stateDatabasePath"])
    checks.require(database.is_file(), "state database missing")
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    checks.require(one(connection, "select count(*) from job_intents") == (10,),
                   "raw job count")

    identities = []
    volume_ids = []
    for case in report["cases"]:
        profile = case["profile"]
        scenario = case["scenario"]
        expected = EXPECTED[scenario]
        label = f"{profile} {scenario}"
        identities.extend([
            case["operationID"], case["vmID"], case["runID"],
            case["executionID"], case["privateDiskID"],
        ])
        checks.require(case["operationState"] == expected["operation"],
                       f"{label} operation")
        checks.require(case.get("operationErrorCode") == expected["error"],
                       f"{label} error code")
        checks.require(case["checkpoint"] == "cleanup-complete", f"{label} checkpoint")
        checks.require(case["vmState"] == "Deleted", f"{label} VM cleanup")
        checks.require(case["cleanupState"] == "done", f"{label} cleanup")
        checks.require(case["executionState"] == expected["execution"],
                       f"{label} execution state")
        checks.require(case["executionReason"] == expected["reason"],
                       f"{label} execution reason")
        checks.require(case.get("executionExitCode") == expected["exit"],
                       f"{label} execution exit")
        observed_signal = case.get("executionSignal")
        signal = expected["signal"]
        checks.require(observed_signal in signal if isinstance(signal, tuple)
                       else observed_signal == signal, f"{label} execution signal")
        checks.require(case["terminationConfirmed"], f"{label} termination")
        checks.require(case["privateDiskState"] == "deleted"
                       and case["privateDiskAbsent"], f"{label} private disk")
        checks.require(case["launchPlanSchemaVersion"] == 3, f"{label} plan schema")
        checks.require(all(case[key] for key in (
            "createOperationRetained", "startOperationRetained",
            "executionOperationRetained", "jobOperationRetained",
        )), f"{label} operation history")

        result = json.loads(case["resultJSON"])
        checks.require(result["vmId"] == case["vmID"]
                       and result["runId"] == case["runID"]
                       and result["executionId"] == case["executionID"],
                       f"{label} public identities")
        checks.require(result["executionState"] == expected["execution"]
                       and result["executionReason"] == expected["reason"],
                       f"{label} public execution")
        checks.require(result["infrastructureState"] == expected["infrastructure"]
                       and result["cleanupState"] == "done",
                       f"{label} public infrastructure")

        plan = load_json(case["planPath"])
        checks.require(plan["schemaVersion"] == 3 and plan["profile"] == profile,
                       f"{label} raw plan")
        plan_volumes = {item["destination"]: item for item in plan["volumeFilesystems"]}
        checks.require(set(plan_volumes) == {"/rw", "/ro"}, f"{label} destinations")
        checks.require(Path(case["bootstrapPath"]).is_file(), f"{label} bootstrap")
        events = [json.loads(line) for line in Path(case["journalPath"]).read_text().splitlines()]
        kinds = [event["kind"] for event in events]
        checks.require(kinds[0] == "starting" and "ready" in kinds,
                       f"{label} ready journal")
        checks.require(kinds[-1] == "stopped", f"{label} stopped journal")
        checks.require(Path(case["serialPath"]).stat().st_size > 0, f"{label} serial")

        volumes = {volume["destination"]: volume for volume in case["volumes"]}
        checks.require(set(volumes) == {"/rw", "/ro"}, f"{label} report volumes")
        for destination, read_only in (("/rw", False), ("/ro", True)):
            volume = volumes[destination]
            volume_ids.append(volume["diskID"])
            identities.append(volume["diskID"])
            planned = plan_volumes[destination]
            checks.require(volume["readOnly"] is read_only
                           and planned["readOnly"] is read_only,
                           f"{label} {destination} mode")
            checks.require(planned["path"] == volume["path"]
                           and planned["identity"] == volume["planIdentity"],
                           f"{label} {destination} plan authority")
            checks.require(volume["state"] == "ready" and volume["exists"],
                           f"{label} {destination} retained")
            checks.require(volume["attachments"] == 0 and volume["liveLeases"] == 0,
                           f"{label} {destination} released")
            checks.require(one(connection,
                "select name,state,file_identity,capacity_bytes from disks where id=?",
                (volume["diskID"],)) == (
                    volume["name"], "ready", volume["fileIdentity"], 128 * 1_048_576),
                f"{label} {destination} raw disk")

        writable = inspect_volume(binary, volumes["/rw"]["path"])
        read_only = inspect_volume(binary, volumes["/ro"]["path"])
        if scenario == "start-failure":
            checks.require(writable.get("result") is None
                           and writable.get("readOnlyWriteStatus") is None,
                           f"{label} pristine writable volume")
        else:
            checks.require(writable.get("result")
                           == f"koala-{profile}-{scenario}-outcome",
                           f"{label} writable marker")
            checks.require(isinstance(writable.get("readOnlyWriteStatus"), int)
                           and writable["readOnlyWriteStatus"] != 0,
                           f"{label} denied-write status")
        checks.require(read_only.get("result") is None
                       and read_only.get("readOnlyWriteStatus") is None,
                       f"{label} read-only volume unchanged")

        checks.require(one(connection, """
            select state,checkpoint,vm_id,run_id,execution_id,writable_disk_id
            from job_intents where operation_id=?
        """, (case["operationID"],)) == (
            "done", "cleanup-complete", case["vmID"], case["runID"],
            case["executionID"], case["privateDiskID"]), f"{label} raw job intent")
        checks.require(one(connection,
            "select state,error_code from operations where id=?",
            (case["operationID"],)) == (expected["operation"], expected["error"]),
            f"{label} raw outer operation")
        checks.require(one(connection,
            """select state,reason,coalesce(observed_exit_code,exit_code),
                      coalesce(observed_signal,signal)
               from executions where id=?""",
            (case["executionID"],)) == (
                expected["execution"], expected["reason"], expected["exit"],
                observed_signal), f"{label} raw execution")
        checks.require(one(connection,
            "select termination_confirmed_at from runs where id=?", (case["runID"],))[0]
            is not None, f"{label} raw termination")
        checks.require(one(connection,
            """select v.observed_state,c.state from vms v
               join cleanup_intents c on c.vm_id=v.id where v.id=?""",
            (case["vmID"],))
            == ("Deleted", "done"), f"{label} raw VM cleanup")
        checks.require(one(connection,
            "select state from disks where id=?", (case["privateDiskID"],))
            == ("deleted",), f"{label} raw private disk")
        enforcement = expected.get("enforcement")
        row = one(connection, """
            select ee.reason,ee.checkpoint,o.state
            from execution_enforcements ee join operations o on o.id=ee.operation_id
            where ee.execution_id=?
        """, (case["executionID"],))
        checks.require(row == ((enforcement, "completed", "succeeded")
                       if enforcement else None), f"{label} enforcement")

    checks.require(len(identities) == len(set(identities)), "durable identities unique")
    placeholders = ",".join("?" for _ in volume_ids)
    checks.require(one(connection,
        f"select count(*) from disk_attachments where disk_id in ({placeholders})",
        volume_ids) == (0,), "raw attachments remain")
    checks.require(one(connection,
        f"select count(*) from leases where disk_id in ({placeholders}) and released_at is null",
        volume_ids) == (0,), "raw live leases remain")
    connection.close()
    print(f"W03C2C2B2B validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
