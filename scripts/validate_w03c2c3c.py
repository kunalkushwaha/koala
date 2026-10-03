#!/usr/bin/env python3
import json
import sqlite3
import subprocess
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W03C2C3C validation failed: {message}")


def load(path):
    return json.loads(Path(path).read_text())


def rows(connection, query, parameters=()):
    return [dict(row) for row in connection.execute(query, parameters)]


def one(connection, query, parameters=()):
    values = rows(connection, query, parameters)
    return values[0] if len(values) == 1 else None


def available_kib(path):
    lines = Path(path).read_text().splitlines()
    if len(lines) < 2:
        return None
    return int(lines[-1].split()[3])


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03c2c3c.py EVIDENCE FIXTURE")
    evidence = Path(sys.argv[1]).resolve()
    fixture = Path(sys.argv[2]).resolve()
    checks = Checks()

    ready = load(evidence / "control" / "pressure-ready.json")
    report = load(evidence / "control" / "pressure-report.json")
    boundary = load(evidence / "control" / "enospc-boundary.json")
    final = load(evidence / "control" / "pressure-final.json")
    identity = ready["identity"]

    checks.require(fixture.is_file(), "signed fixture retained")
    checks.require(ready["schemaVersion"] == boundary["schemaVersion"]
                   == final["schemaVersion"] == 1, "evidence schema versions")
    checks.require(final["identity"] == identity, "stable durable identity")
    checks.require(ready["workerPID"] > 1 and ready["workerStartIdentity"],
                   "exact worker authority")
    checks.require(report == {
        "actions": [{"reason": "disk", "result": "confirmed",
                     "runID": identity["runID"]}],
        "disk": "critical", "memory": "normal", "overall": "critical",
    }, "one confirmed disk-pressure action for the exact run")

    control = evidence / "control"
    pre_executions = load(control / "pre-pressure-executions.json")
    pre_vms = load(control / "pre-pressure-vms.json")
    pre_runs = load(control / "pre-pressure-runs.json")
    checks.require([(row["id"], row["state"]) for row in pre_executions]
                   == [(identity["executionID"], "running")],
                   "one running primary before pressure")
    checks.require([(row["id"], row["observed_state"]) for row in pre_vms]
                   == [(identity["vmID"], "Running")], "VM live before pressure")
    checks.require(len(pre_runs) == 1 and pre_runs[0]["id"] == identity["runID"]
                   and pre_runs[0]["owner_pid"] == ready["workerPID"]
                   and pre_runs[0]["termination_confirmed_at"] is None,
                   "exact live worker run before pressure")
    enospc_vms = load(control / "enospc-vms.json")
    checks.require([(row["cleanup_state"], row["checkpoint"]) for row in enospc_vms]
                   == [("done", "deleted")], "raw cleanup row done at ENOSPC")

    pressure_free = available_kib(evidence / "df-pressure.txt")
    full_free = available_kib(evidence / "df-full.txt")
    recovered_free = available_kib(evidence / "df-recovered.txt")
    checks.require(pressure_free is not None and pressure_free < 96 * 1024,
                   "mounted APFS free space below task reserve")
    checks.require(full_free is not None and full_free <= pressure_free,
                   "ENOSPC sample did not gain space")
    checks.require(recovered_free is not None and recovered_free > pressure_free,
                   "deleting task fillers recovered space")
    checks.require((evidence / "enospc-dd-status.txt").read_text().strip() != "0",
                   "tail filler reached a real write failure")
    checks.require("No space left on device" in
                   (evidence / "enospc-dd.stderr").read_text(), "dd reported ENOSPC")
    filesystem = load(evidence / "filesystem.json")
    checks.require(filesystem["outputDevice"] == filesystem["storageDevice"],
                   "state and storage share mounted APFS device")
    checks.require(filesystem["mountDevice"].startswith("/dev/disk"),
                   "dedicated disk image device")

    checks.require(boundary["terminationConfirmed"], "termination confirmed before cleanup")
    checks.require(boundary["vmState"] == "Deleted"
                   and boundary["cleanupState"] == "done", "cleanup completed at ENOSPC")
    checks.require(boundary["privateDiskState"] == "deleted"
                   and not boundary["privateDiskExists"],
                   "private disk removed at ENOSPC")
    checks.require(boundary["namedVolumeStates"] == ["ready", "ready"],
                   "named volumes retained at ENOSPC")
    checks.require(boundary["namedVolumeAttachments"] == 0
                   and boundary["namedVolumeLiveLeases"] == 0,
                   "named volume owners released at ENOSPC")
    checks.require(boundary["executionState"] == "failed"
                   and boundary["executionReason"] == "lost",
                   "pressure-stopped execution recorded lost")
    checks.require(boundary["liveReservationBytes"] == 0,
                   "reservations released after confirmed stop")

    checks.require(final["checkpoint"] == "cleanup-complete"
                   and final["cleanupState"] == "done", "cleanup converged")
    checks.require(final["vmState"] == "Deleted" and final["terminationConfirmed"],
                   "final VM deleted after termination")
    checks.require(final["operationState"] == "failed"
                   and final["operationErrorCode"] == "EXECUTION_LOST",
                   "outer operation retains pressure loss")
    checks.require(final["executionState"] == "failed"
                   and final["executionReason"] == "lost",
                   "final execution retains pressure loss")
    checks.require(final["privateDiskState"] == "deleted"
                   and not final["privateDiskExists"], "private disk deleted on recovery")
    checks.require(final["namedVolumeStates"] == ["ready", "ready"],
                   "named volumes survive recovery")
    checks.require(final["namedVolumeAttachments"] == 0
                   and final["namedVolumeLiveLeases"] == 0,
                   "named volume owners released")
    checks.require(final["liveReservationBytes"] == 0, "all reservations released")

    writable = load(evidence / "writable-inspection.json")
    read_only = load(evidence / "read-only-inspection.json")
    checks.require(writable.get("result") == ready["marker"], "writable marker retained")
    checks.require(isinstance(writable.get("readOnlyWriteStatus"), int)
                   and writable["readOnlyWriteStatus"] != 0, "read-only denial retained")
    checks.require(read_only.get("result") is None
                   and read_only.get("readOnlyWriteStatus") is None,
                   "read-only volume unchanged")
    checks.require((evidence / "sentinel-before.sha256").read_text()
                   == (evidence / "sentinel-after.sha256").read_text(),
                   "sentinel unchanged")

    events = [json.loads(line) for line in
              (evidence / "runtime" / "events.jsonl").read_text().splitlines()]
    kinds = [event["kind"] for event in events]
    for kind in ("starting", "ready", "execution-intent", "execution-started",
                 "stopping", "stopped"):
        checks.require(kinds.count(kind) == 1, f"one journal {kind}")
    checks.require("execution-result" not in kinds,
                   "pressure loss did not fabricate guest result")
    checks.require(load(evidence / "runtime" / "plan.json")["schemaVersion"] == 3,
                   "launch plan retained")
    checks.require((evidence / "runtime" / "bootstrap.json").is_file()
                   and (evidence / "runtime" / "serial.log").stat().st_size > 0,
                   "bootstrap and serial retained")

    database = evidence / "final-state.sqlite3"
    connection = sqlite3.connect(f"file:{database}?mode=ro&immutable=1", uri=True)
    connection.row_factory = sqlite3.Row
    checks.require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                   "database integrity")
    checks.require(connection.execute("pragma foreign_key_check").fetchall() == [],
                   "database foreign keys")
    checks.require(one(connection,
        "select state,checkpoint,error_code from operations where id=?",
        (identity["operationID"],)) == {
            "state": final["operationState"], "checkpoint": "cleanup-complete",
            "error_code": final.get("operationErrorCode")}, "outer operation row")
    checks.require(one(connection,
        "select state,reason from executions where id=?", (identity["executionID"],)) == {
            "state": final["executionState"], "reason": final.get("executionReason")},
        "execution row")
    checks.require(one(connection,
        "select observed_state from vms where id=?", (identity["vmID"],))
        == {"observed_state": "Deleted"}, "VM row")
    checks.require(one(connection,
        "select state,checkpoint from cleanup_intents where vm_id=?", (identity["vmID"],))
        == {"state": "done", "checkpoint": "deleted"}, "cleanup row")
    checks.require(one(connection,
        "select termination_confirmed_at from runs where id=?", (identity["runID"],))
        ["termination_confirmed_at"] is not None, "run termination row")
    checks.require(one(connection,
        "select state from disks where id=?", (identity["writableDiskID"],))
        == {"state": "deleted"}, "private disk row")
    checks.require(one(connection,
        "select count(*) value from operations where vm_id=? and kind='pressure-stop'",
        (identity["vmID"],)) == {"value": 1}, "one pressure-stop operation")
    checks.require(one(connection,
        "select count(*) value from executions where run_id=?", (identity["runID"],))
        == {"value": 1}, "one primary execution")
    checks.require(one(connection,
        "select count(*) value from reservations where run_id=? and released_at is null",
        (identity["runID"],)) == {"value": 0}, "no live reservations")
    checks.require(one(connection,
        "select count(*) value from leases where run_id=? and released_at is null",
        (identity["runID"],)) == {"value": 0}, "no live leases")
    checks.require(one(connection,
        "select count(*) value from disk_attachments where vm_id=?", (identity["vmID"],))
        == {"value": 0}, "no disk attachments")
    named = rows(connection,
        "select id,state from disks where id in (?,?) order by id",
        (ready["writableVolumeID"], ready["readOnlyVolumeID"]))
    checks.require(len(named) == 2 and all(row["state"] == "ready" for row in named),
                   "named volume rows retained")
    connection.close()

    signature = subprocess.run(
        ["codesign", "--verify", "--deep", "--strict", "--verbose=4", fixture],
        text=True, capture_output=True)
    checks.require(signature.returncode == 0, "fixture code signature")
    entitlement_text = (evidence / "entitlements.plist").read_text()
    checks.require("com.apple.security.virtualization" in entitlement_text,
                   "virtualization entitlement")
    checks.require((evidence / "image-detached.txt").read_text().strip() == "detached",
                   "disk image detached")
    process = load(evidence / "process-pressure.json")
    checks.require(process["pid"] == ready["workerPID"]
                   and process["processStartIdentity"] == ready["workerStartIdentity"],
                   "worker process identity captured")

    print(f"W03C2C3C validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
