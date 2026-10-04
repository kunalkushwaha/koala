#!/usr/bin/env python3
import json
import pathlib
import sqlite3
import sys

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


def require(condition: bool, label: str, checks: list[str]) -> None:
    if not condition:
        raise SystemExit(f"FAIL: {label}")
    checks.append(label)


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03a.py EVIDENCE REPOSITORY")
    evidence = pathlib.Path(sys.argv[1]).resolve()
    repository = pathlib.Path(sys.argv[2]).resolve()
    checks: list[str] = []
    report = json.loads((evidence / "fixture/report.json").read_text())
    enforcement = report["enforcement"]

    require(report["migratedVersion"] == CURRENT_SCHEMA, "fixture installed state current schema", checks)
    require(enforcement["replayPreservedDeadline"],
            "keyed retry preserved the original deadline", checks)
    require(enforcement["deadlineAt"] == "2027-01-01T00:01:04.000Z",
            "persisted deadline retained its accepted UTC value", checks)
    require(enforcement["reason"] == "cancelled",
            "host cancellation reason won durable result", checks)
    require(enforcement["observedSignal"] == 15,
            "guest signal remained separate observed evidence", checks)
    require(enforcement["checkpoint"] == "completed",
            "enforcement reached its durable terminal checkpoint", checks)
    require(enforcement["operationState"] == "succeeded",
            "cancellation operation completed successfully", checks)

    database = sqlite3.connect(evidence / "fixture/enforcement/state.sqlite3")
    try:
        require(database.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                "raw database reports current schema", checks)
        require(database.execute("pragma integrity_check").fetchone()[0] == "ok",
                "raw database integrity passed", checks)
        require(not database.execute("pragma foreign_key_check").fetchall(),
                "raw database foreign keys passed", checks)
        row = database.execute(
            "select state,reason,exit_code,signal,observed_exit_code,observed_signal,"
            "vm_stopped_for_enforcement from executions"
        ).fetchone()
        require(row == ("failed", "cancelled", None, None, None, 15, 0),
                "raw execution separates host reason from guest signal", checks)
        row = database.execute(
            "select reason,checkpoint,completed_at from execution_enforcements"
        ).fetchone()
        require(row[0:2] == ("cancelled", "completed") and row[2],
                "raw enforcement row is durable and complete", checks)
        expiries = database.execute(
            "select expires_at from idempotency_keys order by scope,key"
        ).fetchall()
        require(expiries == [("2027-01-02T00:00:07.000Z",)],
                "terminal execution idempotency retention is bounded", checks)
    finally:
        database.close()

    source = repository / "Sources/KoalaCore/Resources/state-v3.sql"
    contract = repository / "docs/contracts/state-v3.sql"
    require(source.read_bytes() == contract.read_bytes(),
            "bundled migration matches the reviewed contract", checks)
    schema = json.loads(
        (repository / "docs/contracts/schemas/worker-execution.schema.json").read_text())
    operations = schema["$defs"]["ExecutionRequest"]["properties"]["operation"]["enum"]
    require("execution-cancel" in operations,
            "worker execution contract includes authenticated cancellation", checks)

    required_tests = {
        "core-tests.txt": [
            "stateV3MigrationMatchesContractAndPersistsImmutableDeadline",
            "enforcementFirstReasonWinsAndPreservesGuestSignalEvidence",
        ],
        "worker-tests.txt": [
            "concurrentCancellationIssuesOneTermKillSequenceAndOneResult",
            "executionEndpointAuthenticatesBindsResponseAndRejectsReplay",
        ],
        "execution-tests.txt": [
            "deadlineIsImmutableAcrossRetryAndExpiresAfterResumeRescan",
            "alreadyDueAdmissionEnforcesAfterLifecycleLockIsReleased",
            "cancelWinsDeadlineRaceAndReplaysOneDurableOperation",
            "pendingEnforcementResumesAfterManagerRestartAndUnavailableGuestStopsVM",
            "restartAfterKillOrStopCheckpointDoesNotResignalGuest",
            "primaryProcessTimeoutIsPersistedAsHostDeadline",
        ],
    }
    for name, tests in required_tests.items():
        output = (evidence / name).read_text()
        require("Test run with" in output and "passed" in output,
                f"{name} passed", checks)
        for test in tests:
            require(test in output, f"{test} executed", checks)
    release = (evidence / "release-build.txt").read_text()
    require("Build complete!" in release or
            ("Build of product" in release and "complete!" in release),
            "optimized build completed", checks)

    result = {"schemaVersion": 1, "status": "pass", "checks": len(checks),
              "details": checks}
    (evidence / "validation.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
