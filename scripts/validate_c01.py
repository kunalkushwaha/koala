#!/usr/bin/env python3
"""Validate C01 runtime evidence and database invariants independently."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import stat
import sys
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


ROOT = Path(__file__).resolve().parent.parent
SENTINEL = b"KOALA-C01-MUST-NOT-PERSIST-SECRET"


class Checks:
    def __init__(self): self.count = 0
    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition: raise AssertionError(message)


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def database_checks(path: Path, checks: Checks, *, version: int = CURRENT_SCHEMA):
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        checks.require(connection.execute("PRAGMA user_version").fetchone()[0] == version,
                       f"wrong schema version: {path}")
        checks.require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                       f"integrity failed: {path}")
        checks.require(not list(connection.execute("PRAGMA foreign_key_check")),
                       f"foreign keys failed: {path}")
    finally:
        connection.close()


def scalar(path: Path, sql: str):
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try: return connection.execute(sql).fetchone()[0]
    finally: connection.close()


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_c01.py EVIDENCE", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    report = load(evidence / "report.json")
    work = evidence / "work"
    checks = Checks()

    checks.require(report["schemaVersion"] == 1, "report schema changed")
    checks.require(report["beforeCommitExit"] == 86, "pre-commit crash not injected")
    checks.require(report["beforeCommitVMCount"] == 0, "pre-commit rows survived")
    checks.require(report["afterCommitExit"] == 86, "post-commit crash not injected")
    checks.require(report["afterCommitVMCount"] == 1, "committed VM disappeared")
    checks.require(report["afterCommitCleanupCount"] == 1,
                   "committed cleanup intent disappeared")
    checks.require(report["migrationCrashExit"] == 86, "migration crash not injected")
    checks.require(report["migrationVersionAfterCrash"] == 0
                   and report["migrationTablesAfterCrash"] == 0,
                   "interrupted migration did not roll back")
    checks.require(report["migratedVersion"] == CURRENT_SCHEMA and report["migrationBackupCount"] == 2,
                   "migration recovery/backup count wrong")
    checks.require(report["unsupportedDowngradeExit"] == 74,
                   "newer schema was not rejected")
    checks.require(report["lockContentionExit"] == 73,
                   "second manager acquired lock")

    exercise = report["exercise"]
    for key in ("invalidJobRejected", "duplicateNameRejected",
                "generationConflictRejected", "duplicateLiveRunRejected",
                "duplicateDiskLeaseRejected",
                "journalGapRejected", "terminalOperationWithoutCompletionRejected",
                "cleanupSkipRejected"):
        checks.require(exercise[key] is True, f"exercise failed: {key}")
    checks.require(exercise["journalReplayAfterPruneHighWater"] == 2,
                   "pruned replay moved high-water mark")
    checks.require(exercise["journalFinalHighWater"] == 3,
                   "journal did not advance contiguously")
    checks.require(exercise["cleanupState"] == "waiting_termination",
                   "cleanup checkpoint missing")
    checks.require(exercise["operationCheckpoint"] == "termination-confirmed",
                   "operation checkpoint missing")
    checks.require(exercise["liveLeaseCountBeforeTermination"] == 1
                   and exercise["liveReservationBytesBeforeTermination"] == 448 << 20,
                   "run ownership accounting wrong")
    checks.require(exercise["liveLeaseCountAfterTermination"] == 0
                   and exercise["liveReservationBytesAfterTermination"] == 0,
                   "confirmed termination did not release ownership")
    checks.require(exercise["integrity"] == "ok"
                   and exercise["foreignKeyViolations"] == 0,
                   "exercise database integrity failed")

    full = report["databaseFull"]
    checks.require(full["databaseFullObserved"] is True
                   and 0 < full["successfulFillMutations"] < 1000,
                   "bounded database did not fill")
    checks.require(full["ownerRunPreserved"] is True
                   and full["ownerLeasePreserved"] is True
                   and full["ownerReservationBytes"] == 256 << 20,
                   "database-full lost ownership")
    checks.require(full["emergencyReserveReleased"] is True,
                   "emergency reserve was unavailable")
    checks.require(full["integrity"] == "ok" and full["foreignKeyViolations"] == 0,
                   "full database integrity failed")
    checks.require(report["secretSentinelAbsent"] is True, "secret sentinel persisted")

    databases = {
        "crash-before": work / "crash-before/state.sqlite3",
        "crash-after": work / "crash-after/state.sqlite3",
        "migration": work / "migration/state.sqlite3",
        "exercise": work / "exercise/state.sqlite3",
        "full": work / "full/state.sqlite3",
    }
    for name, path in databases.items():
        checks.require(path.is_file(), f"missing {name} database")
        database_checks(path, checks)
        checks.require(stat.S_IMODE(path.stat().st_mode) == 0o600,
                       f"unsafe database permissions: {name}")
        checks.require(stat.S_IMODE(path.parent.stat().st_mode) == 0o700,
                       f"unsafe state-root permissions: {name}")
        lock = path.parent / "manager.lock"
        checks.require(lock.is_file() and not lock.is_symlink()
                       and stat.S_IMODE(lock.stat().st_mode) == 0o600,
                       f"unsafe manager-lock permissions: {name}")
        reserve = path.parent / "emergency.reserve"
        if name != "full":
            checks.require(reserve.is_file() and not reserve.is_symlink()
                           and stat.S_IMODE(reserve.stat().st_mode) == 0o600,
                           f"unsafe emergency-reserve permissions: {name}")

    before = databases["crash-before"]
    checks.require(scalar(before, "SELECT count(*) FROM vms") == 0
                   and scalar(before, "SELECT count(*) FROM operations") == 0
                   and scalar(before, "SELECT count(*) FROM cleanup_intents") == 0,
                   "pre-commit transaction was partial")
    after = databases["crash-after"]
    checks.require(scalar(after, "SELECT count(*) FROM vms") == 1
                   and scalar(after, "SELECT count(*) FROM vm_specs") == 1
                   and scalar(after, "SELECT count(*) FROM operations") == 1
                   and scalar(after, "SELECT count(*) FROM cleanup_intents") == 1,
                   "post-commit transaction was incomplete")
    exercise_db = databases["exercise"]
    checks.require(scalar(exercise_db,
        "SELECT count(*) FROM vm_specs WHERE vm_id='vm-1'") == 2,
        "immutable spec history missing")
    checks.require(scalar(exercise_db,
        "SELECT last_ingested_sequence FROM runs WHERE id='run-1'") == 3,
        "durable journal high-water mark wrong")
    checks.require(scalar(exercise_db,
        "SELECT count(*) FROM worker_events WHERE run_id='run-1'") == 1,
        "event pruning/replay rows wrong")
    full_db = databases["full"]
    checks.require(scalar(full_db,
        "SELECT count(*) FROM runs WHERE id='owner-run' AND termination_confirmed_at IS NULL") == 1,
        "owner run missing after SQLITE_FULL")
    checks.require(scalar(full_db,
        "SELECT count(*) FROM leases WHERE run_id='owner-run' AND released_at IS NULL") == 1,
        "owner lease missing after SQLITE_FULL")
    expected_full_vms = 1 + full["successfulFillMutations"]
    checks.require(scalar(full_db, "SELECT count(*) FROM vms") == expected_full_vms
                   and scalar(full_db, "SELECT count(*) FROM vm_specs") == expected_full_vms
                   and scalar(full_db, "SELECT count(*) FROM operations")
                       == expected_full_vms + 1,
                   "SQLITE_FULL left a partial mutation")

    backups = sorted((work / "migration/backups").glob("*.sqlite3"))
    checks.require(len(backups) == 2, "verified migration backups missing")
    checks.require(stat.S_IMODE((work / "migration/backups").stat().st_mode) == 0o700,
                   "unsafe backup-directory permissions")
    for backup in backups:
        database_checks(backup, checks, version=0)
        checks.require(stat.S_IMODE(backup.stat().st_mode) == 0o600,
                       "unsafe backup permissions")

    newer = work / "newer/state.sqlite3"
    checks.require(scalar(newer, "PRAGMA user_version") == CURRENT_SCHEMA + 1,
                   "downgrade attempt changed schema version")
    checks.require(str(scalar(newer, "PRAGMA journal_mode")).lower() == "delete",
                   "downgrade rejection changed persistent journal mode")

    contract = (ROOT / "docs/contracts/state.sql").read_bytes()
    bundled = (ROOT / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes()
    checks.require(contract == bundled, "bundled schema drifted from F10 contract")
    checks.require(hashlib.sha256(contract).hexdigest() == hashlib.sha256(bundled).hexdigest(),
                   "schema digest mismatch")
    for path in work.rglob("*"):
        if path.is_file():
            checks.require(SENTINEL not in path.read_bytes(), f"secret sentinel in {path}")

    result = {"schemaVersion": 1, "status": "ok", "checks": checks.count,
              "sqliteVersion": sqlite3.sqlite_version,
              "reportSHA256": hashlib.sha256((evidence / "report.json").read_bytes()).hexdigest()}
    (evidence / "validation.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (AssertionError, KeyError, sqlite3.DatabaseError) as error:
        print(f"C01 validation failed: {error}", file=sys.stderr)
        raise SystemExit(1)
