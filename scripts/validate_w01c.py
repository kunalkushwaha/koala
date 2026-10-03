#!/usr/bin/env python3
"""Independently validate W01C real-profile execution evidence."""

from __future__ import annotations

import json
import sys
from pathlib import Path


def main() -> int:
    evidence = Path(sys.argv[1]).resolve()
    report = json.loads((evidence / "hardware" / "report.json").read_text())
    checks: list[str] = []

    def require(condition: bool, message: str) -> None:
        if not condition:
            raise AssertionError(message)
        checks.append(message)

    require(report.get("schemaVersion") == 1, "hardware report schema is v1")
    require(report.get("adapterCommit") == "bc994b88df46207fad7775b0eabc51947e315881",
            "hardware report binds the pinned Containerization adapter")
    profiles = report.get("profiles", [])
    require([item.get("profile") for item in profiles] == ["lean", "full"],
            "lean and full production profiles both ran")
    expected = {
        "structured-marker": ("completed", "exited", 0, None),
        "numeric-user": ("completed", "exited", 0, None),
        "nonzero": ("completed", "exited", 23, None),
        "exit-137": ("completed", "exited", 137, None),
        "signal-9": ("completed", "signaled", None, 9),
        "missing": ("failed", "start_failed", None, None),
        "no-shell-expansion": ("completed", "exited", 0, None),
        "journal-recovery": ("completed", "exited", 17, None),
        "primary": ("completed", "exited", 0, None),
    }
    for profile in profiles:
        name = profile["profile"]
        require(profile.get("bootReady") is True, f"{name} reached production ready")
        require(profile.get("duplicateMarkerCount") == 1,
                f"{name} duplicate UUID produced one guest marker")
        require(profile.get("injectionFileAbsent") is True,
                f"{name} argv remained non-shell data")
        require(profile.get("recoveredInFlightByQuery") is True,
                f"{name} manager-style query recovered the in-flight result")
        require(profile.get("additionalCompletionLeftReady") is True,
                f"{name} additional completion left the VM ready")
        require(profile.get("primaryTerminalBeforeTeardown") is True,
                f"{name} primary terminal result preceded teardown")
        require(profile.get("terminationConfirmed") is True,
                f"{name} normal teardown was confirmed")
        require(profile.get("lossStateAtStop") == "running",
                f"{name} loss boundary began with an acknowledged running command")
        require(profile.get("uncertainCommandWasNotReplayed") is True,
                f"{name} interrupted command did not complete or replay")
        require(profile.get("lossTerminationConfirmed") is True,
                f"{name} loss teardown was confirmed")

        executions = {item["label"]: item for item in profile.get("executions", [])}
        require(set(executions) == set(expected), f"{name} execution matrix is complete")
        for label, values in expected.items():
            item = executions[label]
            actual = (item.get("state"), item.get("reason"),
                      item.get("exitCode"), item.get("signal"))
            require(actual == values, f"{name} {label} normalized result is correct")
            record = item.get("resultRecord", "")
            if label == "signal-9":
                require(record == "v1 signal 9\n", f"{name} signal is guest-authoritative")
            elif label == "exit-137":
                require(record == "v1 exit 137\n", f"{name} exit 137 is not inferred as signal")
            elif label == "missing":
                require(record.startswith("v1 start_failed ") and record.endswith("\n"),
                        f"{name} pre-exec failure is guest-authoritative")

        records = [json.loads(line) for line in Path(profile["journal"]).read_text().splitlines()]
        intents = [item for item in records if item["kind"] == "execution-intent"]
        starts = [item for item in records if item["kind"] == "execution-started"]
        results = [item for item in records if item["kind"] == "execution-result"]
        ids = [item["payload"]["executionId"] for item in intents]
        require(len(ids) == len(set(ids)) == len(expected),
                f"{name} durable journal contains one intent per execution UUID")
        require(len(starts) == len(expected) and len(results) == len(expected),
                f"{name} journal has one acknowledged start and result per execution")
        for item in starts + results:
            matching = [intent for intent in intents
                        if intent["payload"]["executionId"] == item["payload"]["executionId"]]
            require(len(matching) == 1 and matching[0]["payload"]["requestDigest"] ==
                    item["payload"]["requestDigest"],
                    f"{name} journal result remains UUID/digest bound")

        loss = [json.loads(line) for line in Path(profile["lossJournal"]).read_text().splitlines()]
        loss_id = profile["lossExecutionID"]
        loss_kinds = [item["kind"] for item in loss
                      if item.get("payload", {}).get("executionId") == loss_id]
        require(loss_kinds == ["execution-intent", "execution-started"],
                f"{name} uncertain execution was never given a fabricated result")

    guest = (evidence / "guest-helper-build.txt").read_text(errors="replace")
    require("v1 exit 137" in guest and "v1 signal 9" in guest and
            "v1 start_failed 2" in guest,
            "Linux guest self-test retained exit, signal and start-failure records")
    unit = (evidence / "worker-tests.txt").read_text(errors="replace")
    require("recorded an issue" not in unit and "Test run with" in unit and "passed after" in unit,
            "KoalaWorker behavioral suite passed")
    result = {"schemaVersion": 1, "checks": len(checks), "results": checks}
    (evidence / "validation-report.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(f"W01C validation passed: {len(checks)} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
