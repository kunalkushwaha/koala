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
            raise SystemExit(f"W03C2C3A validation failed: {message}")


def load(path):
    return json.loads(Path(path).read_text())


def one(connection, query, parameters=()):
    row = connection.execute(query, parameters).fetchone()
    return None if row is None else tuple(row)


def inspect_volume(binary, path):
    return json.loads(subprocess.check_output(
        [str(binary), "inspect-volume", str(path)], text=True))


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03c2c3a.py EVIDENCE FIXTURE")
    evidence = Path(sys.argv[1]).resolve()
    binary = Path(sys.argv[2]).resolve()
    hardware = evidence if (evidence / "report.json").is_file() else evidence / "hardware"
    report = load(hardware / "report.json")
    checks = Checks()
    # Reused on stored evidence: v5 introduced the job ledger this case needs.
    checks.require(5 <= report["schemaVersion"] <= CURRENT_SCHEMA, "schema version")
    checks.require(binary.is_file(), "signed fixture missing")
    checks.require(report["workerPID"] > 1, "worker PID")
    checks.require(bool(report["workerStartIdentity"]), "worker start identity")
    phases = report["phases"]
    expected_phases = [
        "running", "termination-unknown", "reattached",
        "confirmed-loss", "cleanup-complete",
    ]
    checks.require([phase["phase"] for phase in phases] == expected_phases,
                   "phase order")
    for phase in phases:
        phase_file = load(hardware / "disruption-phases" / f"{phase['phase']}.json")
        checks.require(phase_file == phase, f"{phase['phase']} immutable snapshot")

    running, uncertain, reattached, lost, cleaned = phases
    for phase in (running, uncertain, reattached):
        label = phase["phase"]
        checks.require(phase["executionState"] == "running"
                       and phase.get("executionReason") is None,
                       f"{label} execution retained")
        checks.require(not phase["terminationConfirmed"], f"{label} termination")
        checks.require(phase["runLiveLeases"] == 3, f"{label} run leases")
        checks.require(phase["runLiveReservationBytes"] == 640 * 1_048_576,
                       f"{label} run reservations")
        checks.require(phase["totalLiveReservationBytes"] == 640 * 1_048_576,
                       f"{label} total reservations")
        checks.require(phase["privateDiskState"] == "ready"
                       and phase["privateDiskExists"], f"{label} private disk")
        checks.require(phase["volumeAttachments"] == 2
                       and phase["volumeLiveLeases"] == 2,
                       f"{label} volume ownership")
        checks.require(phase["vmSpecArtifactReferences"] == 2
                       and phase["operationArtifactReferences"] == 0,
                       f"{label} artifact ownership")
        checks.require(not phase["runtimeLeaseAvailable"], f"{label} runtime lease")
    checks.require(running["vmState"] == "Running", "initial running state")
    checks.require(running["jobCheckpoint"] == "execution-active", "initial job checkpoint")
    checks.require(uncertain["vmState"] == "TerminationUnknown",
                   "hung control uncertainty")
    checks.require(uncertain["jobCheckpoint"] == "termination-uncertain",
                   "public uncertainty checkpoint")
    checks.require(reattached["vmState"] == "Running", "reattached state")
    checks.require(reattached["jobCheckpoint"] == "termination-uncertain",
                   "reattachment preserves outer retry")

    checks.require(lost["vmState"] == "Deleting", "confirmed loss deletion gate")
    checks.require(lost["executionState"] == "failed"
                   and lost["executionReason"] == "lost", "confirmed execution loss")
    checks.require(lost["terminationConfirmed"], "confirmed loss termination")
    checks.require(lost["runLiveLeases"] == 0
                   and lost["runLiveReservationBytes"] == 0,
                   "confirmed loss run ownership release")
    checks.require(lost["privateDiskState"] == "ready"
                   and lost["privateDiskExists"], "private disk retained at loss edge")
    checks.require(lost["volumeAttachments"] == 0
                   and lost["volumeLiveLeases"] == 0,
                   "volume ownership released at loss edge")
    checks.require(lost["runtimeLeaseAvailable"], "kernel runtime lease released")
    checks.require(cleaned["vmState"] == "Deleted"
                   and cleaned["jobCheckpoint"] == "cleanup-complete",
                   "cleanup completion phase")
    checks.require(cleaned["executionState"] == "failed"
                   and cleaned["executionReason"] == "lost", "lost result retained")
    checks.require(cleaned["operationState"] == "failed", "outer operation failed")
    checks.require(cleaned["privateDiskState"] == "deleted"
                   and not cleaned["privateDiskExists"], "private disk deleted")
    checks.require(cleaned["runLiveLeases"] == 0
                   and cleaned["totalLiveReservationBytes"] == 0,
                   "final ownership released")

    case = report["final"]
    checks.require(case["profile"] == "lean"
                   and case["scenario"] == "worker-disruption", "final case identity")
    checks.require(case["operationState"] == "failed"
                   and case["operationErrorCode"] == "EXECUTION_LOST",
                   "outer loss result")
    checks.require(case["checkpoint"] == "cleanup-complete"
                   and case["cleanupState"] == "done", "outer cleanup result")
    checks.require(case["executionState"] == "failed"
                   and case["executionReason"] == "lost", "final execution")
    checks.require(case.get("executionExitCode") is None
                   and case.get("executionSignal") is None,
                   "no fabricated terminal status")
    checks.require(case["terminationConfirmed"] and case["vmState"] == "Deleted",
                   "final termination")
    checks.require(case["privateDiskState"] == "deleted"
                   and case["privateDiskAbsent"], "final private disk")
    checks.require(case["launchPlanSchemaVersion"] == 3, "launch plan version")
    checks.require(all(case[key] for key in (
        "createOperationRetained", "startOperationRetained",
        "executionOperationRetained", "jobOperationRetained",
    )), "operation history")
    public = json.loads(case["resultJSON"])
    checks.require(public["vmId"] == case["vmID"]
                   and public["runId"] == case["runID"]
                   and public["executionId"] == case["executionID"],
                   "public identities")
    checks.require(public["executionState"] == "failed"
                   and public["executionReason"] == "lost"
                   and public["infrastructureState"] == "failed"
                   and public["cleanupState"] == "done", "public result")

    plan = load(case["planPath"])
    checks.require(plan["schemaVersion"] == 3 and plan["profile"] == "lean",
                   "raw launch plan")
    plan_volumes = {item["destination"]: item for item in plan["volumeFilesystems"]}
    checks.require(set(plan_volumes) == {"/rw", "/ro"}, "plan destinations")
    checks.require(Path(case["bootstrapPath"]).is_file(), "bootstrap retained")
    events = [json.loads(line) for line in Path(case["journalPath"]).read_text().splitlines()]
    kinds = [event["kind"] for event in events]
    checks.require(kinds.count("starting") == 1 and kinds.count("ready") == 1,
                   "worker did not restart")
    checks.require(kinds.count("execution-intent") == 1
                   and kinds.count("execution-started") == 1,
                   "primary did not replay")
    checks.require("execution-result" not in kinds and "stopped" not in kinds,
                   "worker loss did not fabricate journal result")
    checks.require(Path(case["serialPath"]).stat().st_size > 0, "serial retained")

    volumes = {volume["destination"]: volume for volume in case["volumes"]}
    checks.require(set(volumes) == {"/rw", "/ro"}, "final volumes")
    volume_ids = []
    for destination, read_only in (("/rw", False), ("/ro", True)):
        volume = volumes[destination]
        volume_ids.append(volume["diskID"])
        planned = plan_volumes[destination]
        checks.require(volume["readOnly"] is read_only
                       and planned["readOnly"] is read_only, f"{destination} mode")
        checks.require(volume["path"] == planned["path"]
                       and volume["planIdentity"] == planned["identity"],
                       f"{destination} plan authority")
        checks.require(volume["state"] == "ready" and volume["exists"],
                       f"{destination} retained")
        checks.require(volume["attachments"] == 0 and volume["liveLeases"] == 0,
                       f"{destination} released")
    writable = inspect_volume(binary, volumes["/rw"]["path"])
    read_only = inspect_volume(binary, volumes["/ro"]["path"])
    checks.require(writable.get("result") == "koala-lean-worker-disruption-outcome",
                   "writable marker retained")
    checks.require(isinstance(writable.get("readOnlyWriteStatus"), int)
                   and writable["readOnlyWriteStatus"] != 0, "denied-write evidence")
    checks.require(read_only.get("result") is None
                   and read_only.get("readOnlyWriteStatus") is None,
                   "read-only volume unchanged")

    database = Path(report["stateDatabasePath"])
    checks.require(database.is_file(), "state database")
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    checks.require(one(connection, "select state,checkpoint,error_code from operations where id=?",
                       (case["operationID"],))
                   == ("failed", "cleanup-complete", "EXECUTION_LOST"),
                   "raw outer operation")
    checks.require(one(connection, "select state,reason,exit_code,signal from executions where id=?",
                       (case["executionID"],)) == ("failed", "lost", None, None),
                   "raw execution loss")
    checks.require(one(connection, "select termination_confirmed_at from runs where id=?",
                       (case["runID"],))[0] is not None, "raw termination")
    evidence_json = one(connection, "select termination_evidence from runs where id=?",
                        (case["runID"],))[0]
    checks.require(json.loads(evidence_json)["source"] == "process-and-lease-absent",
                   "confirmed absence authority")
    checks.require(one(connection, "select observed_state from vms where id=?",
                       (case["vmID"],)) == ("Deleted",), "raw VM")
    checks.require(one(connection, "select state,checkpoint from cleanup_intents where vm_id=?",
                       (case["vmID"],)) == ("done", "deleted"), "raw cleanup")
    checks.require(one(connection, "select state from disks where id=?",
                       (case["privateDiskID"],)) == ("deleted",), "raw private disk")
    checks.require(one(connection, """
        select count(*) from operations where vm_id=? and kind='reconcile'
          and checkpoint='termination-unknown' and error_code='RECOVERY_UNCERTAIN'
    """, (case["vmID"],)) == (1,), "one uncertainty operation")
    checks.require(one(connection, """
        select count(*) from operations where vm_id=? and kind='reconcile'
          and checkpoint='worker-reattached' and state='succeeded'
    """, (case["vmID"],)) == (1,), "one reattachment operation")
    checks.require(one(connection, """
        select count(*) from operations where vm_id=? and kind='reconcile'
          and checkpoint='termination-confirmed' and error_code='WORKER_LOST'
    """, (case["vmID"],)) == (1,), "one confirmed-loss operation")
    checks.require(one(connection, "select count(*) from executions where run_id=?",
                       (case["runID"],)) == (1,), "one primary execution")
    placeholders = ",".join("?" for _ in volume_ids)
    checks.require(one(connection,
        f"select count(*) from disk_attachments where disk_id in ({placeholders})",
        volume_ids) == (0,), "raw volume attachments")
    checks.require(one(connection,
        f"select count(*) from leases where disk_id in ({placeholders}) and released_at is null",
        volume_ids) == (0,), "raw live volume leases")
    checks.require(one(connection,
        "select count(*) from reservations where run_id=? and released_at is null",
        (case["runID"],)) == (0,), "raw live reservations")
    connection.close()
    print(f"W03C2C3A validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
