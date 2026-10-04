#!/usr/bin/env python3
import hashlib
import json
import pathlib
import sqlite3
import stat
import sys

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03b.py EVIDENCE REPOSITORY")
    evidence = pathlib.Path(sys.argv[1]).resolve()
    repository = pathlib.Path(sys.argv[2]).resolve()
    fixture = evidence / "fixture"
    report = json.loads((fixture / "report.json").read_text())
    checks: list[str] = []

    def require(value: bool, label: str) -> None:
        if not value:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    require(report["schemaVersion"] == 1 and report["migratedVersion"] == CURRENT_SCHEMA,
            "fixture installed current state schema")
    success = report["success"]
    require(success["vmState"] == "Deleted" and success["cleanupState"] == "done",
            "successful cleanup tombstoned the job")
    require(success["writableState"] == "deleted" and not success["writableExists"],
            "successful cleanup removed the private writable disk")
    require(success["volumeState"] == "ready" and success["volumeExists"]
            and success["volumeAttachmentCount"] == 0,
            "named volume survived with only its job attachment removed")
    require(success["createOperationState"] == "failed"
            and success["preparationBytes"] == 0,
            "history survived and operation preparation reservation released")

    retry = report["retry"]
    require(retry["retainedState"] == "removing"
            and retry["retainedAttemptCount"] == 1
            and retry["retainedError"] == "CLEANUP_FAILED"
            and retry["retainedDiskState"] == "deleting",
            "unlink failure retained durable retry state")
    require(retry["finalState"] == "Deleted"
            and retry["finalCleanupState"] == "done"
            and retry["finalAttemptCount"] == 0,
            "replacement coordinator resumed and completed cleanup")
    require(retry["retainedExecutionState"] == "completed"
            and retry["retainedExecutionReason"] == "exited"
            and retry["retainedExecutionExitCode"] == 7,
            "execution result survived VM tombstoning")

    retained = report["retained"]
    require(retained == {
        "vmState": "TerminationUnknown",
        "cleanupState": "waiting_termination",
        "diskState": "ready",
        "diskExists": True,
        "liveLeaseCount": 1,
        "liveReservationBytes": 96,
    }, "termination-unknown retained disk and run ownership")

    for case in ("success", "retry", "retained"):
        database = sqlite3.connect(fixture / case / "state/state.sqlite3")
        try:
            require(database.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                    f"{case} database uses current schema")
            require(database.execute("pragma integrity_check").fetchone()[0] == "ok",
                    f"{case} database integrity passed")
            require(not database.execute("pragma foreign_key_check").fetchall(),
                    f"{case} database foreign keys passed")
            if case == "success":
                require(database.execute(
                    "select observed_state from vms where id='job-success'").fetchone()[0]
                    == "Deleted", "raw success VM is tombstoned")
                require(database.execute(
                    "select state,attempt_count from cleanup_intents "
                    "where vm_id='job-success'").fetchone() == ("done", 0),
                    "raw success cleanup intent is terminal")
                require(database.execute(
                    "select kind,state from disks order by kind").fetchall()
                    == [("volume", "ready"), ("writable", "deleted")],
                    "raw success disk ownership is scoped")
                require(database.execute(
                    "select count(*) from disk_attachments").fetchone()[0] == 0,
                    "raw success attachment was detached")
                require(database.execute(
                    "select count(*) from reservations where released_at is null")
                    .fetchone()[0] == 0,
                    "raw success operation reservation released")
            elif case == "retry":
                require(database.execute(
                    "select state,reason,exit_code from executions").fetchone()
                    == ("completed", "exited", 7),
                    "raw retry database retained execution result")
                require(database.execute(
                    "select count(*) from operations where kind='remove'").fetchone()[0] == 1,
                    "retry used one stable cleanup operation")
                require(database.execute(
                    "select count(*) from leases where released_at is null").fetchone()[0] == 0,
                    "retry completion left no live disk lease")
            else:
                require(database.execute(
                    "select count(*) from runs where termination_confirmed_at is null")
                    .fetchone()[0] == 1,
                    "raw retained run remains unterminated")
                require(database.execute(
                    "select count(*) from leases where released_at is null")
                    .fetchone()[0] == 1,
                    "raw retained disk lease remains live")
                require(database.execute(
                    "select coalesce(sum(bytes),0) from reservations "
                    "where released_at is null").fetchone()[0] == 96,
                    "raw retained reservations remain live")
        finally:
            database.close()

    volumes = list((fixture / "success/storage/volumes").glob("*/data.ext4"))
    require(len(volumes) == 1 and stat.S_ISREG(volumes[0].lstat().st_mode),
            "one regular named-volume file survives")
    require(not list((fixture / "success/storage/vms").glob("*/writable.ext4")),
            "no private writable file survives successful cleanup")
    retained_disks = list((fixture / "retained/storage/vms").glob("*/writable.ext4"))
    require(len(retained_disks) == 1 and stat.S_ISREG(retained_disks[0].lstat().st_mode),
            "termination-unknown writable file remains regular and present")
    require(not any(path.is_symlink() for path in fixture.rglob("*")),
            "fixture storage contains no followed symlink")

    contract = (repository / "docs/contracts/state-v4.sql").read_bytes()
    bundled = (repository / "Sources/KoalaCore/Resources/state-v4.sql").read_bytes()
    require(contract == bundled, "bundled state-v4 migration matches reviewed contract")
    manifest = json.loads((repository /
        "docs/contracts/generated/contract-manifest.json").read_text())
    require(manifest["generatorVersion"] == 6
            and any(item["path"] == "state-v4.sql" for item in manifest["files"]),
            "frozen manifest includes state-v4 migration")

    logs = {
        name: (evidence / name).read_text(errors="replace")
        for name in ("core-tests.txt", "runtime-tests.txt", "storage-tests.txt")
    }
    for name, content in logs.items():
        require("Test run with" in content and "passed after" in content
                and "recorded an issue" not in content,
                f"{name} reports no Swift Testing issue")
    for test in (
        "cleanupStateKeepsTerminationGateAndReleasesOnlyOperationResources",
        "cleanupHandlesAbsentAndStagedPreparationWithoutLeaking",
        "cleanupRetrySurvivesCoordinatorRestartAfterUnlinkFailure",
        "repeatedFailureAdvancesBackoffWithoutReplayingCompletedCheckpoints",
        "symlinkSubstitutionRetainsJobAndRecordsRedactedFailure",
    ):
        require(test in "\n".join(logs.values()), f"{test} executed")
    require("Build of product 'koala-cleanup-fixture' complete!" in
            (evidence / "release-build.txt").read_text(errors="replace"),
            "optimized cleanup fixture built")

    result = {
        "schemaVersion": 1,
        "status": "pass",
        "checks": len(checks),
        "details": checks,
        "reportSHA256": hashlib.sha256(
            (fixture / "report.json").read_bytes()).hexdigest(),
    }
    (evidence / "validation.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
