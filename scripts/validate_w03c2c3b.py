#!/usr/bin/env python3
import json
import plistlib
import sqlite3
import subprocess
import sys
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W03C2C3B validation failed: {message}")


def load(path):
    value = Path(path).read_text().strip()
    return json.loads(value) if value else []


def rows(connection, query, parameters=()):
    return [dict(row) for row in connection.execute(query, parameters)]


def one(connection, query, parameters=()):
    values = rows(connection, query, parameters)
    return values[0] if len(values) == 1 else None


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03c2c3b.py EVIDENCE FIXTURE")
    evidence = Path(sys.argv[1]).resolve()
    fixture = Path(sys.argv[2]).resolve()
    checks = Checks()
    checks.require(fixture.is_file(), "signed fixture")
    for boundary in ("accepted", "execution-active", "termination-confirmed"):
        root = evidence / "hardware" / boundary
        config = load(root / "replacement.json")
        identity = config["identity"]
        first = load(root / "manager-first.json")
        replacement = load(root / "manager-replacement.json")
        checks.require(config["schemaVersion"] == 1 and config["boundary"] == boundary,
                       f"{boundary} configuration")
        checks.require(first["schemaVersion"] == replacement["schemaVersion"] == 1,
                       f"{boundary} report versions")
        checks.require(first["boundary"] == replacement["boundary"] == boundary,
                       f"{boundary} report identity")
        checks.require(first["pid"] > 1 and replacement["pid"] > 1
                       and first["pid"] != replacement["pid"],
                       f"{boundary} distinct manager PIDs")
        checks.require(first["managerInstanceID"] != replacement["managerInstanceID"],
                       f"{boundary} distinct manager instances")
        checks.require(not first["terminal"] and replacement["terminal"],
                       f"{boundary} replacement terminal")
        checks.require(replacement["checkpoint"] == "cleanup-complete",
                       f"{boundary} final checkpoint")
        checks.require((root / "manager-gate-reached").read_text().strip() == boundary,
                       f"{boundary} exact gate")
        with (root / "manager.plist").open("rb") as stream:
            plist = plistlib.load(stream)
        checks.require(plist.get("AbandonProcessGroup") is True,
                       f"{boundary} abandons process group")
        checks.require(plist.get("KeepAlive") is False,
                       f"{boundary} keep-alive disabled")
        checks.require(plist.get("ProcessType") == "Interactive",
                       f"{boundary} interactive process type")
        checks.require(plist.get("LimitLoadToSessionType") == "Aqua",
                       f"{boundary} Aqua session")
        for path in (root, root / "replacement.json", root / "artifacts" / "fixture-artifacts.json",
                     root / "manager.plist", root / "manager-gate-reached",
                     root / "manager-gate-release", root / "manager-first.json",
                     root / "manager-replacement.json"):
            expected = 0o700 if path == root else 0o600
            checks.require(path.stat().st_mode & 0o777 == expected,
                           f"{boundary} owner-only {path.name}")

        database = root / "state" / "state.sqlite3"
        connection = sqlite3.connect(f"file:{database}?mode=ro&immutable=1", uri=True)
        connection.row_factory = sqlite3.Row
        checks.require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                       f"{boundary} database integrity")
        checks.require(connection.execute("pragma foreign_key_check").fetchall() == [],
                       f"{boundary} foreign keys")
        operation = one(connection,
            "select state,checkpoint,error_code from operations where id=?",
            (identity["operationID"],))
        checks.require(operation == {
            "state": "succeeded", "checkpoint": "cleanup-complete", "error_code": None},
            f"{boundary} outer operation")
        execution = one(connection,
            "select state,reason,exit_code,signal from executions where id=?",
            (identity["executionID"],))
        checks.require(execution == {
            "state": "completed", "reason": "exited", "exit_code": 0, "signal": None},
            f"{boundary} execution outcome")
        checks.require(one(connection,
            "select v.observed_state,c.state cleanup_state from vms v join cleanup_intents c on c.vm_id=v.id where v.id=?",
            (identity["vmID"],))
            == {"observed_state": "Deleted", "cleanup_state": "done"},
            f"{boundary} final VM")
        run = one(connection,
            "select owner_pid,owner_start_identity,termination_confirmed_at from runs where id=?",
            (identity["runID"],))
        checks.require(run and run["owner_pid"] > 1 and run["owner_start_identity"]
                       and run["termination_confirmed_at"], f"{boundary} run authority")
        checks.require(one(connection,
            "select state from disks where id=?", (identity["writableDiskID"],))
            == {"state": "deleted"}, f"{boundary} private disk deleted")
        volume_rows = rows(connection,
            "select id,relative_path,state from disks where id in (?,?) order by id",
            (config["writableVolumeID"], config["readOnlyVolumeID"]))
        checks.require(len(volume_rows) == 2 and all(x["state"] == "ready" for x in volume_rows),
                       f"{boundary} named volumes retained")
        checks.require(one(connection,
            "select count(*) value from executions where run_id=?", (identity["runID"],))
            == {"value": 1}, f"{boundary} one execution")
        checks.require(one(connection,
            "select count(*) value from leases where run_id=? and released_at is null",
            (identity["runID"],)) == {"value": 0}, f"{boundary} leases released")
        checks.require(one(connection,
            "select count(*) value from reservations where run_id=? and released_at is null",
            (identity["runID"],)) == {"value": 0}, f"{boundary} reservations released")
        checks.require(one(connection,
            "select count(*) value from disk_attachments where vm_id=?", (identity["vmID"],))
            == {"value": 0}, f"{boundary} attachments released")
        connection.close()

        pre_vms = load(root / "pre-kill-vms.json")
        pre_exec = load(root / "pre-kill-executions.json")
        pre_runs = load(root / "pre-kill-runs.json")
        if boundary == "accepted":
            checks.require(pre_vms == [] and pre_exec == [] and pre_runs == [],
                           "accepted pre-kill is pre-materialization")
        elif boundary == "execution-active":
            checks.require(len(pre_vms) == len(pre_exec) == len(pre_runs) == 1,
                           "active pre-kill identities")
            checks.require(pre_vms[0]["observed_state"] == "Running"
                           and pre_exec[0]["state"] == "running"
                           and pre_runs[0]["termination_confirmed_at"] is None,
                           "active pre-kill state")
            checks.require(identity["runID"] in replacement["recoveredRunIDs"],
                           "active run recovered")
            process = load(root / "worker-first.json")
            checks.require(process["pid"] == pre_runs[0]["owner_pid"]
                           and process["processStartIdentity"]
                           == pre_runs[0]["owner_start_identity"],
                           "active exact worker identity")
        else:
            checks.require(len(pre_vms) == len(pre_exec) == len(pre_runs) == 1,
                           "confirmed pre-kill identities")
            checks.require(pre_vms[0]["observed_state"] == "Deleting"
                           and pre_exec[0]["state"] == "completed"
                           and pre_runs[0]["termination_confirmed_at"] is not None,
                           "confirmed pre-kill state")

        events = [json.loads(line) for line in (root / "journal-final.jsonl").read_text().splitlines()]
        kinds = [event["kind"] for event in events]
        for kind in ("starting", "ready", "execution-intent", "execution-started",
                     "execution-result", "stopped"):
            checks.require(kinds.count(kind) == 1, f"{boundary} one journal {kind}")
        checks.require((root / "serial-final.log").stat().st_size > 0,
                       f"{boundary} serial retained")
        checks.require(load(root / "plan-final.json")["schemaVersion"] == 3,
                       f"{boundary} plan retained")
        storage = root / "storage"
        writable = next(x for x in volume_rows if x["id"] == config["writableVolumeID"])
        read_only = next(x for x in volume_rows if x["id"] == config["readOnlyVolumeID"])
        writable_result = json.loads(subprocess.check_output(
            [fixture, "inspect-volume", storage / writable["relative_path"]], text=True))
        read_only_result = json.loads(subprocess.check_output(
            [fixture, "inspect-volume", storage / read_only["relative_path"]], text=True))
        checks.require(writable_result.get("result") == config["marker"],
                       f"{boundary} marker retained")
        checks.require(writable_result.get("readOnlyWriteStatus", 0) != 0,
                       f"{boundary} denied write retained")
        checks.require(read_only_result.get("result") is None,
                       f"{boundary} read-only unchanged")
    print(f"W03C2C3B validation passed: {checks.count} checks")


if __name__ == "__main__": main()
