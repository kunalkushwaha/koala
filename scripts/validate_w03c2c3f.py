#!/usr/bin/env python3
import json
import sqlite3
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W03C2C3F validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    report = json.loads((evidence / "case" / "hung-deadline.json").read_text())
    cases = {c["name"]: c for c in report["cases"]}
    checks = Checks()
    checks.require(set(cases) == {"hung-worker", "term-ignored"}, "both cases")
    db = sqlite3.connect(f"file:{evidence / 'final-state.sqlite3'}?mode=ro&immutable=1", uri=True)
    checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok", "integrity")
    checks.require(db.execute("pragma foreign_key_check").fetchall() == [], "foreign keys")

    hung = cases["hung-worker"]
    at = hung.get("hung") or {}
    checks.require(at["vmState"] == "TerminationUnknown", "hung worker: VM in TerminationUnknown")
    checks.require(at["executionState"] == "running" and at["enforcementCheckpoint"] == "vm-stopping",
                   "hung worker: timeout decided, execution not fabricated terminal")
    checks.require(at["liveReservations"] >= 1 and at["liveLeases"] >= 2
                   and at["attachments"] == 1 and at["privateDiskExists"]
                   and at["cleanupState"] != "done", "hung worker: every owned resource retained")
    checks.require(hung.get("reattachedState") == "Running:-", "same worker reauthenticated")
    checks.require(hung["finalOwnerPID"] == hung["workerPID"], "no replacement worker")
    checks.require(hung["vmStoppedForEnforcement"] and hung["final"]["executionReason"] == "timed_out",
                   "hung worker: converged by VM stop for enforcement")
    term = cases["term-ignored"]
    checks.require(term.get("observedSignal") == 9 and not term["vmStoppedForEnforcement"]
                   and term["final"]["executionReason"] == "timed_out",
                   "TERM ignored: killed with observed SIGKILL, VM not stopped for enforcement")
    checks.require(term.get("hung") is None, "TERM case needed no uncertainty")

    for name, case in cases.items():
        identity = case["identity"]
        final = case["final"]
        checks.require(case["operationState"] == "failed"
                       and case["operationErrorCode"] == "EXECUTION_TIMED_OUT", f"{name} outcome")
        checks.require(final["vmState"] == "Deleted" and final["cleanupState"] == "done"
                       and not final["privateDiskExists"] and final["liveReservations"] == 0
                       and final["liveLeases"] == 0 and final["attachments"] == 0,
                       f"{name} cleaned and released")
        checks.require(db.execute("select count(*) from runs where vm_id=?",
                                  (identity["vmID"],)).fetchone()[0] == 1, f"{name} one run")
        checks.require(db.execute("select count(*) from executions where run_id=?",
                                  (identity["runID"],)).fetchone()[0] == 1, f"{name} one execution")
        escalations = db.execute(
            "select count(*) from operations where vm_id=? and kind='execution-enforcement'",
            (identity["vmID"],)).fetchone()[0]
        checks.require((escalations >= 1) == (name == "hung-worker"),
                       f"{name} VM-stop escalation only when control hung")
        kinds = [json.loads(line)["kind"] for line in
                 (evidence / "runs" / identity["runID"] / "events.jsonl").read_text().splitlines()]
        checks.require(kinds.count("starting") == 1 and kinds.count("execution-started") == 1,
                       f"{name} one worker and one primary start")
        if name == "term-ignored":
            checks.require(kinds.count("execution-cancel-term") == 1
                           and kinds.count("execution-cancel-kill") == 1,
                           "one TERM sequence and one group kill")
        else:
            # The stopped worker never processed the cancel; the VM stop decided.
            checks.require(kinds.count("execution-cancel-term") <= 1,
                           f"{name} at most one TERM sequence")
    print(f"W03C2C3F validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
