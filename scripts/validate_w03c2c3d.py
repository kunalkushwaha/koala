#!/usr/bin/env python3
import json
import sqlite3
import subprocess
import sys
from datetime import datetime
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W03C2C3D validation failed: {message}")


def load(path):
    text = Path(path).read_text().strip()
    return json.loads(text) if text else []


def instant(value):
    """Parses Koala ISO-8601 timestamps and Swift JSONEncoder dates."""
    if isinstance(value, (int, float)):
        # JSONEncoder's default date strategy: seconds since 2001-01-01.
        return value + 978_307_200
    return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def one(connection, query, parameters=()):
    values = [dict(row) for row in connection.execute(query, parameters)]
    return values[0] if len(values) == 1 else None


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_w03c2c3d.py EVIDENCE FIXTURE")
    evidence = Path(sys.argv[1]).resolve()
    fixture = Path(sys.argv[2]).resolve()
    control = evidence / "control"
    checks = Checks()

    ready = load(control / "sleep-ready.json")
    final = load(control / "sleep-final.json")
    expired = final["expired"]
    after = final["afterWake"]
    identity = ready["identity"]
    checks.require(ready["schemaVersion"] == final["schemaVersion"] == 1, "schema versions")
    checks.require(expired["identity"] == identity, "stable expired-job identity")
    checks.require(after["identity"]["operationID"] != identity["operationID"]
                   and after["identity"]["runID"] != identity["runID"],
                   "distinct after-wake job")

    # Validity: the host really slept across the persisted deadline. Dark
    # wakes deliver no IOKit notification, so the system power log is the
    # independent source for the sleep period and the first resume.
    deadline = instant(ready["deadlineAt"])
    events = final["powerEvents"]
    # A sleep requested from a dark wake delivers no will-sleep notification;
    # the last clock sample before sleep is then the readiness sample.
    sleeps = [event for event in events
              if event["kind"] == "will-sleep" and instant(event["wallTime"]) < deadline]
    sleep = sleeps[-1] if sleeps else ready["readyClock"]
    sleep_wall = instant(sleep["wallTime"])
    checks.require(sleep_wall < deadline, "pre-sleep clock sample before the deadline")
    log_entries = []
    for line in (evidence / "pmset-sleep-wake-log.txt").read_text().splitlines():
        head = line.split("\t", 1)[0]
        parts = head.split(None, 3)
        if len(parts) == 4 and parts[3].strip() in ("Sleep", "Wake", "DarkWake"):
            when = datetime.strptime(" ".join(parts[:3]), "%Y-%m-%d %H:%M:%S %z")
            log_entries.append((when.timestamp(), parts[3].strip()))
    log_sleep = [entry for entry in log_entries
                 if entry[1] == "Sleep" and sleep_wall - 2 <= entry[0] <= deadline]
    checks.require(log_sleep, "power log records sleep before the deadline")
    resumes = [entry for entry in log_entries
               if entry[1] in ("Wake", "DarkWake") and entry[0] > log_sleep[0][0]]
    checks.require(resumes, "power log records a resume after that sleep")
    resume_wall, resume_kind = resumes[0]
    checks.require(resume_wall > deadline,
                   "host stayed asleep through the deadline")
    trigger = final["afterWakeTriggeredBy"]
    candidates = [event for event in events
                  if event["kind"] in ("has-powered-on", "resumed")
                  and instant(event["wallTime"]) >= deadline]
    checks.require(candidates and candidates[0] == trigger,
                   "after-wake job triggered by the first post-deadline resume")
    slept = (trigger["continuousNanoseconds"] - trigger["absoluteNanoseconds"]
             - (sleep["continuousNanoseconds"] - sleep["absoluteNanoseconds"])) / 1e9
    checks.require(slept >= deadline - sleep_wall,
                   f"host clocks show real sleep (slept {slept:.1f}s)")
    checks.require(instant(ready["readyClock"]["wallTime"]) <= sleep_wall,
                   "job running before sleep")
    wake_wall = resume_wall

    # Nothing was enforced before the host slept.
    pre_enforcements = load(control / "pre-sleep-enforcements.json")
    pre_executions = load(control / "pre-sleep-executions.json")
    checks.require(pre_enforcements == [], "no enforcement before sleep")
    checks.require([(row["id"], row["state"]) for row in pre_executions]
                   == [(identity["executionID"], "running")],
                   "one running primary before sleep")

    # Wake-time enforcement precedes new guest work.
    enforcement = final["enforcement"]
    requested = instant(enforcement["requestedAt"])
    checks.require(enforcement["reason"] == "timed_out"
                   and enforcement["checkpoint"] == "completed", "timed_out enforcement completed")
    checks.require(requested >= deadline, "enforced no earlier than the deadline")
    checks.require(requested >= resume_wall, f"enforced after the {resume_kind} resume")
    passes = final["wakeRecoveryPasses"]
    checks.require(len(passes) >= 1 and all(
        item.get("deadlineError") is None and item.get("cleanupError") is None
        and item.get("deadlineRescanCompletedAt") is not None
        and item.get("cleanupRescanCompletedAt") is not None for item in passes),
        "wake recovery passes completed without errors")
    checks.require(any(instant(item["startedAt"]) >= wake_wall for item in passes),
                   "wake recovery ran after the resume")

    database = evidence / "final-state.sqlite3"
    connection = sqlite3.connect(f"file:{database}?mode=ro&immutable=1", uri=True)
    connection.row_factory = sqlite3.Row
    checks.require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                   "database integrity")
    checks.require(connection.execute("pragma foreign_key_check").fetchall() == [],
                   "database foreign keys")
    after_run = one(connection, "select started_at from runs where id=?",
                    (after["identity"]["runID"],))
    checks.require(after_run is not None and instant(after_run["started_at"]) > requested,
                   "expired deadline accepted before the new run was admitted")
    expired_run = one(connection,
        "select owner_pid,owner_start_identity,termination_confirmed_at from runs where id=?",
        (identity["runID"],))
    checks.require(expired_run["owner_pid"] == ready["workerPID"]
                   and expired_run["owner_start_identity"] == ready["workerStartIdentity"],
                   "expired job kept its original worker")
    confirmed = instant(expired_run["termination_confirmed_at"])
    checks.require(confirmed >= requested,
                   "expired job terminated only by the deadline enforcement")
    early_stops = connection.execute(
        "select kind,created_at from operations where vm_id=? and kind in "
        "('stop','pressure-stop','remove')", (identity["vmID"],)).fetchall()
    checks.require(all(instant(row[1]) >= requested for row in early_stops),
                   "no stop or removal of the expired job before enforcement")
    for table in ("reservations", "leases"):
        rows = connection.execute(
            f"select released_at from {table} where run_id=?", (identity["runID"],)).fetchall()
        checks.require(rows and all(row[0] is not None and instant(row[0]) >= confirmed
                                    for row in rows),
                       f"{table} released only after termination confirmation")
    for job in (identity, after["identity"]):
        checks.require(one(connection,
            "select count(*) value from runs where vm_id=?", (job["vmID"],)) == {"value": 1},
            "one run per job")
        checks.require(one(connection,
            "select count(*) value from executions where run_id=?", (job["runID"],))
            == {"value": 1}, "one primary per job")
        checks.require(one(connection,
            "select state,checkpoint from cleanup_intents where vm_id=?", (job["vmID"],))
            == {"state": "done", "checkpoint": "deleted"}, "cleanup row done")
    checks.require(one(connection,
        "select state,reason,exit_code from executions where id=?",
        (identity["executionID"],)) == {
            "state": "failed", "reason": "timed_out", "exit_code": None},
        "expired execution row")
    checks.require(one(connection,
        "select count(*) value from reservations where released_at is null") == {"value": 0},
        "no live reservations")
    checks.require(one(connection,
        "select count(*) value from leases where released_at is null") == {"value": 0},
        "no live leases")
    connection.close()

    checks.require(expired["operationState"] == "failed"
                   and expired.get("operationErrorCode") == "EXECUTION_TIMED_OUT",
                   "expired job outcome")
    checks.require(expired["executionState"] == "failed"
                   and expired.get("executionReason") == "timed_out"
                   and expired.get("executionExitCode") is None, "no fabricated guest exit")
    checks.require(after["operationState"] == "succeeded"
                   and after["executionState"] == "completed"
                   and after.get("executionReason") == "exited"
                   and after.get("executionExitCode") == 0, "after-wake job succeeded")
    for outcome in (expired, after):
        checks.require(outcome["checkpoint"] == "cleanup-complete"
                       and outcome["cleanupState"] == "done"
                       and outcome["vmState"] == "Deleted"
                       and outcome["terminationConfirmed"], "job converged and deleted")
        checks.require(outcome["privateDiskState"] == "deleted"
                       and not outcome["privateDiskExists"], "private disk deleted")
    checks.require(final["writableVolumeState"] == "ready"
                   and final["writableVolumeLiveLeases"] == 0, "named volume retained")
    checks.require(final["liveReservationBytes"] == 0, "all reservations released")
    writable = load(evidence / "writable-inspection.json")
    checks.require(writable.get("result") == ready["marker"], "named-volume marker retained")

    journal = evidence / "runtime" / identity["runID"] / "events.jsonl"
    kinds = [json.loads(line)["kind"] for line in journal.read_text().splitlines()]
    for kind in ("starting", "ready", "execution-intent", "execution-started"):
        checks.require(kinds.count(kind) == 1, f"one expired-job journal {kind}")
    checks.require((evidence / "runtime" / identity["runID"] / "serial.log").stat().st_size > 0,
                   "serial log retained")
    processes = (evidence / "processes-final.txt").read_text()
    runtime_root = str(Path(ready["runtimeDirectory"]).parent)
    staged = str(Path(ready["stateDatabasePath"]).parents[4] / "r")
    checks.require(runtime_root not in processes and staged not in processes,
                   "no fixture worker survives")

    signature = subprocess.run(
        ["codesign", "--verify", "--deep", "--strict", "--verbose=4", fixture],
        text=True, capture_output=True)
    checks.require(signature.returncode == 0, "fixture code signature")
    checks.require("com.apple.security.virtualization"
                   in (evidence / "entitlements.plist").read_text(), "virtualization entitlement")

    print(f"W03C2C3D validation passed: {checks.count} checks; slept {slept:.1f}s, "
          f"first resume {resume_kind}, enforced {requested - wake_wall:+.2f}s after it")


if __name__ == "__main__":
    main()
