#!/usr/bin/env python3
"""Independently validate W03C2C1 workload-root and cleanup evidence."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import stat
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition:
            raise AssertionError(message)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as source:
        while block := source.read(8 << 20):
            value.update(block)
    return value.hexdigest()


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_w03c2c1.py <evidence>", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    fixture = evidence / "hardware"
    report = json.loads((fixture / "report.json").read_text())
    checks = Checks()
    checks.require(report["schemaVersion"] == 1, "report schema changed")
    checks.require(report["launchPlanSchemaVersion"] == 2, "launch plan is not v2")
    checks.require(report["distinctDiskRoles"], "disk roles alias")

    prepared = Path(report["preparedArtifactPath"])
    workload = Path(report["workloadRootPath"])
    control = Path(report["controlRootPath"])
    checks.require(prepared.is_file() and control.is_file(), "verified roots missing")
    checks.require(prepared != workload, "prepared artifact was attached without VZ staging")
    checks.require(workload != control, "workload and control roots alias")
    # The VZ staging clone is measured while the run is live (it is per-run
    # scratch, removed once termination is confirmed; C09D).
    launch = json.loads((fixture / "launch-workload-root.json").read_text())
    checks.require(launch["path"] == str(workload), "launch evidence names the staged root")
    checks.require(report["workloadRootDigest"] == f"sha256:{digest(prepared)}"
                   == launch["digest"], "prepared or staged digest changed")
    checks.require(stat.S_IMODE(prepared.stat().st_mode) == 0o400,
                   "prepared root is not immutable")
    checks.require(launch["mode"] == 0o600, "VZ staging root mode changed")
    identity = report["workloadRootIdentity"]
    checks.require(identity == launch["identity"], "workload identity differs from launch")
    checks.require(not workload.exists() and not workload.parent.exists(),
                   "per-run scratch survived confirmed termination")
    identity = report["controlRootIdentity"]
    observed = control.stat()
    checks.require(identity["device"] == observed.st_dev
                   and identity["inode"] == observed.st_ino
                   and identity["sizeBytes"] == observed.st_size,
                   "controlRootIdentity does not match retained file")

    checks.require((report["primaryState"], report["primaryReason"],
                    report["primaryExitCode"]) == ("completed", "exited", 0),
                   "primary did not prove workload/control mount separation")
    checks.require(report["terminationConfirmed"], "termination is unconfirmed")
    checks.require((report["vmState"], report["cleanupState"],
                    report["privateDiskState"], report["privateDiskAbsent"])
                   == ("Deleted", "done", "deleted", True),
                   "disposable cleanup did not remove the private disk")
    checks.require(report["preparedPinReleased"], "VM-spec prepared pin leaked")
    for key in ("executionRetained", "createOperationRetained",
                "startOperationRetained", "jobOperationRetained"):
        checks.require(report[key], f"{key} is false")
    for key in ("planPath", "journalPath", "serialPath", "stateDatabasePath"):
        checks.require(Path(report[key]).is_file(), f"missing retained {key}")

    plan = json.loads(Path(report["planPath"]).read_text())
    checks.require(plan["rootFilesystemPath"] == report["workloadRootPath"],
                   "retained plan workload path differs")
    checks.require(plan["controlFilesystemPath"] == report["controlRootPath"],
                   "retained plan control path differs")
    checks.require(plan["writableFilesystemPath"] == report["writableRootPath"],
                   "retained plan writable path differs")

    db = sqlite3.connect(f"file:{report['stateDatabasePath']}?mode=ro", uri=True)
    try:
        checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok"
                       and not db.execute("pragma foreign_key_check").fetchall(),
                       "state database integrity failed")
        vm = db.execute(
            "select observed_state,deleted_at is not null from vms where id=?",
            (report["vmID"],)).fetchone()
        checks.require(vm == ("Deleted", 1), "VM deletion is not durable")
        run = db.execute(
            "select termination_confirmed_at is not null from runs where id=?",
            (report["runID"],)).fetchone()
        checks.require(run == (1,), "run termination is not durable")
        execution = db.execute(
            "select state,reason,exit_code from executions where id=?",
            (report["executionID"],)).fetchone()
        checks.require(execution == ("completed", "exited", 0),
                       "execution result was not retained")
        checks.require(db.execute(
            "select count(*) from artifact_refs where owner_kind='vm_spec' "
            "and owner_id=?", (f"{report['vmID']}:1",)).fetchone()[0] == 0,
            "prepared image VM-spec pin remains")
        checks.require(db.execute(
            "select count(*) from operations where vm_id=?", (report["vmID"],)
        ).fetchone()[0] >= 4, "operation history was pruned")
    finally:
        db.close()

    resolver_log = (evidence / "RuntimeResolverTests.txt").read_text()
    worker_log = (evidence / "KoalaWorkerTests.txt").read_text()
    full_log = (evidence / "full-swift-test.txt").read_text()
    checks.require(
        "leanJobResolverRejectsMissingMultipleWrongKindAndChangedPreparedRoots() passed"
        in resolver_log,
        "prepared-root negative cases did not pass",
    )
    checks.require(
        "backendRejectsAliasedOrIncompleteControlFilesystemBeforeVZ() passed"
        in worker_log,
        "control-root preflight negative cases did not pass",
    )
    checks.require(
        "resolverFailureIsDefinitelyNotStartedWithoutRunArtifacts() passed"
        in full_log,
        "resolver failure was not proven definitely-not-started",
    )
    print(f"W03C2C1 evidence validation passed ({checks.count} checks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
