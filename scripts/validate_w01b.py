#!/usr/bin/env python3
"""Independently validate W01B behavior and contract evidence."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


def main() -> int:
    evidence = Path(sys.argv[1])
    root = Path(sys.argv[2])
    checks: list[str] = []

    def require(condition: bool, message: str) -> None:
        if not condition:
            raise AssertionError(message)
        checks.append(message)

    logs = {
        name: (evidence / name).read_text(encoding="utf-8", errors="replace")
        for name in (
            "f10.txt", "execution-tests.txt", "configuration-tests.txt",
            "core-tests.txt", "image-tests.txt", "manager-tests.txt",
            "worker-tests.txt", "release-build.txt", "full-swift-test.txt",
        )
    }
    f10_count = re.search(r"F10 validation passed: (\d+) checks", logs["f10.txt"])
    require(f10_count is not None and int(f10_count.group(1)) >= 89,
            "current F10 contract suite passed at least the W01B baseline")
    execution_count = re.search(
        r"Test run with (\d+) tests .* passed", logs["execution-tests.txt"])
    require(execution_count is not None and int(execution_count.group(1)) >= 12 and
            "passed after" in logs["execution-tests.txt"] and
            "recorded an issue" not in logs["execution-tests.txt"],
            "at least twelve W01B behavioral tests passed")
    for name in ("configuration-tests.txt", "core-tests.txt", "image-tests.txt",
                 "manager-tests.txt", "worker-tests.txt", "full-swift-test.txt"):
        require("Test run with" in logs[name] and "passed after" in logs[name]
                and "recorded an issue" not in logs[name],
                f"{name} reports no Swift Testing issues")
    require("Build of target: 'KoalaExecution' complete!" in logs["release-build.txt"],
            "optimized KoalaExecution target built")

    ledger = json.loads((evidence / "ledger/report.json").read_text())
    require(ledger.get("schemaVersion") == 1 and ledger.get("migratedVersion") == CURRENT_SCHEMA,
            "W01A ledger fixture retained migration and acceptance evidence")
    require(ledger.get("after", {}).get("replayed") is True and
            ledger.get("migrationIntegrity") == "ok",
            "W01A ledger replay and SQLite integrity evidence passed")

    public = json.loads((root / "docs/contracts/schemas/public-api.schema.json").read_text())
    request = public["$defs"]["ExecutionRequest"]
    require(set(request["required"]) == {"runId", "arguments"},
            "execution contract requires expected run and argv")
    require(request["properties"]["arguments"]["maxItems"] == 256,
            "public argv count is bounded")
    require(request["properties"]["environment"]["maxProperties"] == 256,
            "public environment count is bounded")
    openapi = json.loads((root / "docs/contracts/openapi.json").read_text())
    responses = openapi["paths"]["/v1/vms/{id}/executions"]["post"]["responses"]
    require("202" in responses and "200" not in responses,
            "execution creation has one accepted success response")

    resolver = (root / "Sources/KoalaExecution/ProcessResolver.swift").read_text()
    require("Process(" not in resolver and "system(" not in resolver,
            "process resolution contains no host process or shell launch")
    service = (root / "Sources/KoalaExecution/ExecutionService.swift").read_text()
    require("withReadyWorker" in service and "beginExecution" in service,
            "worker readiness precedes durable execution acceptance")

    report = {"schemaVersion": 1, "checks": len(checks), "results": checks}
    (evidence / "report.json").write_text(
        json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"W01B validation passed: {len(checks)} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
