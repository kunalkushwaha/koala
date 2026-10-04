#!/usr/bin/env python3
import json
import sqlite3
import sys
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w01a.py EVIDENCE REPOSITORY")
    root, repository = Path(sys.argv[1]), Path(sys.argv[2])
    report = json.loads((root / "report.json").read_text())
    checks: list[str] = []

    def require(value: bool, label: str) -> None:
        if not value:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    require(report["schemaVersion"] == 1, "fixture report schema is version one")
    require(report["beforeCrashExit"] == 86, "precommit acceptance crash reached fault point")
    require(not report["before"]["accepted"], "precommit crash rolled back execution")
    require(report["before"].get("operationState") is None,
            "precommit crash rolled back operation")
    require(report["before"].get("intentDigest") is None,
            "precommit crash rolled back intent")
    require(report["afterCrashExit"] == 86, "postcommit acceptance crash reached fault point")
    require(report["after"]["accepted"], "postcommit crash retained execution")
    require(report["after"]["operationState"] == "pending",
            "postcommit operation remains resumable")
    require(report["after"]["intentDigest"] is not None,
            "postcommit intent retains request digest")
    require(report["after"]["replayed"] is True,
            "postcommit retry replays one execution")
    require(report["migrationCrashExit"] == 86, "v2 migration crash reached fault point")
    require(report["migrationAfterCrash"] == {"version": 1, "intentTableCount": 0},
            "v2 migration crash rolled back DDL and version")
    require(report["migratedVersion"] == CURRENT_SCHEMA, "v1 store recovered through current schema")
    require(report["migrationBackupCount"] == 2,
            "each v1 migration attempt retained an integrity-checked backup")
    require(report["migrationIntegrity"] == "ok", "migrated database passed integrity check")

    after = sqlite3.connect(root / "fixture/after/state.sqlite3")
    try:
        require(after.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                "accepted database uses current schema")
        require(after.execute("pragma integrity_check").fetchone()[0] == "ok",
                "accepted database integrity passed")
        require(not after.execute("pragma foreign_key_check").fetchall(),
                "accepted database foreign keys passed")
        require(after.execute("select count(*) from executions").fetchone()[0] == 1,
                "exactly one execution exists after replay")
        require(after.execute("select count(*) from execution_intents").fetchone()[0] == 1,
                "exactly one canonical intent exists after replay")
        require(after.execute("select count(*) from operations where kind='execution'")
                .fetchone()[0] == 1,
                "exactly one execution operation exists after replay")
        require(after.execute("select count(*) from idempotency_keys").fetchone()[0] == 1,
                "exactly one pending idempotency key exists after replay")
        intent = after.execute(
            "select canonical_request_json,request_digest from execution_intents").fetchone()
        require(json.loads(intent[0]) == {"argv": ["/bin/echo", "w01a"]},
                "stored intent is canonical non-secret request JSON")
        require(len(intent[1]) == 64 and all(c in "0123456789abcdef" for c in intent[1]),
                "stored request digest is lowercase SHA-256")
        index_sql = after.execute(
            "select sql from sqlite_master where type='index' and "
            "name='one_primary_execution_per_run'").fetchone()[0]
        require("WHERE kind = 'primary'" in index_sql,
                "schema enforces one primary execution per run")
    finally:
        after.close()

    source_v1 = repository / "Sources/KoalaCore/Resources/state-v1.sql"
    contract_v1 = repository / "docs/contracts/state.sql"
    source_v2 = repository / "Sources/KoalaCore/Resources/state-v2.sql"
    contract_v2 = repository / "docs/contracts/state-v2.sql"
    source_v3 = repository / "Sources/KoalaCore/Resources/state-v3.sql"
    contract_v3 = repository / "docs/contracts/state-v3.sql"
    require(source_v1.read_bytes() == contract_v1.read_bytes(),
            "frozen v1 schema remains byte-identical")
    require(source_v2.read_bytes() == contract_v2.read_bytes(),
            "v2 migration resource matches documented contract")
    require(source_v3.read_bytes() == contract_v3.read_bytes(),
            "v3 migration resource matches documented contract")
    execution_schema = json.loads(
        (repository / "docs/contracts/schemas/worker-execution.schema.json").read_text())
    request = execution_schema["$defs"]["ExecutionRequest"]
    require(request["additionalProperties"] is False,
            "execution request schema rejects unknown authority")
    properties = set(request["properties"])
    require(not properties.intersection({"hostPath", "hostPid", "credential", "signal"}),
            "execution IPC exposes no host path PID credential or signal field")
    spec = execution_schema["$defs"]["ExecutionSpec"]
    require(set(spec["properties"]) == {"argv", "environment", "cwd", "user", "terminal"},
            "execution spec authority is exactly bounded guest process metadata")
    print(json.dumps({"status": "pass", "checks": len(checks), "details": checks}, indent=2))


if __name__ == "__main__":
    main()
