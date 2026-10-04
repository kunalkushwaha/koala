#!/usr/bin/env python3
"""Independent checks over W04B2A evidence: restart reports, ledgers, regressions."""
import json
import re
import sqlite3
import sys
from pathlib import Path

# case: (published, ledger state, error code)
RESTART = {
    "restart-before-publish": (False, "failed", "TRANSFER_INTERRUPTED"),
    "restart-after-prepare": (False, "failed", "TRANSFER_INTERRUPTED"),
    "restart-after-publish": (True, "completed", None),
    "restart-after-record": (True, "completed", None),
}
TESTS = ["reconcileReportsTheSettledOutcomeWithoutAnAgent", "reconcileWaitsForTheTransfersRelayToEnd",
         "lostAgentWithACommitRecordIsReportedCommitted", "malformedAgentOutputKillsAbortsAndReports",
         "restartSettlesCommittingToGuestTransfersWithTheReceiver",
         "restartReconcilesCommitsThroughTheWorkerSocket",
         "reopenedManagerFailsInterruptedStreamsAndKeepsOthers"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W04B2A validation failed: {message}")


def last_line_dir(path):
    lines = path.read_text().strip().splitlines()
    return Path(lines[-1].strip()) if lines else Path("/nonexistent")


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    tests = (evidence / "WorkerTransferTests.txt").read_text() + \
        (evidence / "KoalaTransferTests.txt").read_text()
    for name in TESTS:
        checks.require(f"✔ Test {name}() passed" in tests, f"{name} passed")
    checks.require("✘" not in tests, "no failing focused test")

    report = json.loads((evidence / "restart" / "restart-report.json").read_text())
    cases = {c["name"]: c for c in report["cases"]}
    checks.require(set(cases) == set(RESTART) and all(c["passed"] for c in cases.values()),
                   "all restart cases present and passed")
    for name, (published, state, code) in RESTART.items():
        detail = cases[name]["detail"]
        checks.require("paused=true" in detail and "during=committing" in detail,
                       f"{name}: manager killed while the agent was paused and the ledger committing")
        checks.require(f"published={str(published).lower()}" in detail
                       and f"preserved={str(not published).lower()}" in detail
                       and "clean=true" in detail, f"{name}: filesystem outcome {detail}")
        db = sqlite3.connect(evidence / f"{name}.sqlite3")
        db.row_factory = sqlite3.Row
        rows = db.execute("select state,error_code,manifest_digest from file_transfers").fetchall()
        checks.require(len(rows) == 1 and rows[0]["state"] == state and rows[0]["error_code"] == code
                       and (rows[0]["manifest_digest"] is not None) == published,
                       f"{name}: ledger {[dict(r) for r in rows]}")
        operation = db.execute("select o.state from operations o join file_transfers t "
                               "on o.id=t.operation_id").fetchone()
        checks.require(operation["state"] == ("succeeded" if published else "failed"),
                       f"{name}: operation agrees with the transfer")

    agent = last_line_dir(evidence / "w04a2a-regression.txt")
    checks.require("W04A2A validation passed" in (agent / "validator.stdout").read_text(),
                   "agent regression validated")
    for name in ["macos/results.json", "linux/overlay-root.json", "linux/tmpfs-root.json",
                 "linux/tmpfs-user.json"]:
        results = {c["case"]: c for c in json.loads((agent / name).read_text())["cases"]}
        for case in ["receive-kill-after-prepare-replace", "receive-kill-after-publish-absent",
                     "recover-identity-mismatch", "recover-forged-prepared",
                     "receive-refuses-after-prepare", "receive-state-files"]:
            checks.require(results[case]["passed"], f"{name}: {case}")
    for task in ["w04a2b1", "w04a2b2"]:
        run = last_line_dir(evidence / f"{task}-regression.txt")
        checks.require(f"{task.upper()} validation passed" in (run / "validator.stdout").read_text(),
                       f"{task} regression validated")
    full = (evidence / "full-swift-test.txt").read_text()
    checks.require(re.search(r"✔ Test run with \d+ tests .* passed", full), "full suite passed")
    print(f"W04B2A validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
