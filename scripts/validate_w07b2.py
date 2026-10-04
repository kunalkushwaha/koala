#!/usr/bin/env python3
"""Independent checks over W07B2 evidence: raw curl responses of VM start and
stop on real workers, crash recovery, the state database and processes."""
import json
import sqlite3
import sys
from pathlib import Path


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W07B2 validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    api = evidence / "api"
    checks = Checks()

    def status(name):
        return int((api / f"{name}.status").read_text())

    def body(name):
        text = (api / f"{name}.json").read_text()
        return json.loads(text) if text else None

    def error(name):
        return (body(name) or {}).get("error", {}).get("code")

    vm = body("create")["resourceId"]
    checks.require(body("create-op")["state"] == "succeeded", "VM created")

    # Start: keyed, replayed, running with a current run.
    start = body("start")
    checks.require(status("start") == 202 and start["kind"] == "vm.start", "start accepted")
    checks.require(body("start-replay")["replayed"] is True
                   and body("start-replay")["operationId"] == start["operationId"], "keyed replay")
    run1 = body("start-op")["result"]["runId"]
    checks.require(body("start-op")["state"] == "succeeded", f"start completed {body('start-op')}")
    running = body("inspect-running")
    checks.require(running["observedState"] == "Running" and running["currentRunId"] == run1,
                   "inspect shows the run")
    again = body("start-again")
    checks.require(status("start-again") == 202 and again["state"] == "succeeded",
                   "starting a running VM returns at once")

    # Refusals while running; preconditions.
    checks.require(status("spec-running") == 409 and error("spec-running") == "INVALID_STATE",
                   "spec replacement refused while running")
    checks.require(status("delete-running") == 409 and error("delete-running") == "INVALID_STATE",
                   "removal refused while running")
    checks.require(status("stop-stale") == 412, "stale stop refused")

    # Stop: confirmed; idempotent when stopped.
    checks.require(body("stop-op")["state"] == "succeeded"
                   and body("stop-op")["result"]["runId"] == run1, "stop confirmed")
    stopped = body("inspect-stopped")
    checks.require(stopped["observedState"] == "Stopped" and stopped["currentRunId"] is None, "stopped")
    checks.require(status("stop-again") == 202 and body("stop-again")["state"] == "succeeded",
                   "stopping a stopped VM succeeds without effect")

    # Crash, manager restart, recovery to Failed, restart through the API.
    run2 = body("start-2-op")["result"]["runId"]
    checks.require(body("start-2-op")["state"] == "succeeded" and run2 != run1, "second run")
    checks.require((evidence / "crashed-worker.txt").read_text().split()[1] == "gone", "worker killed")
    checks.require(body("inspect-recovered")["observedState"] == "Failed", "recovery confirmed the crash")
    run3 = body("start-3-op")["result"]["runId"]
    checks.require(body("start-3-op")["state"] == "succeeded" and run3 not in (run1, run2),
                   "the failed VM started again")
    checks.require(body("stop-3-op")["state"] == "succeeded", "and stopped")

    # An interrupted start is terminal and consistent with the VM.
    interrupted = body("start-4-op")
    after = body("inspect-after-interrupt")["observedState"]
    consistent = (interrupted["state"] == "succeeded" and after == "Running") or (
        interrupted["state"] == "failed" and after in ("Stopped", "Failed", "TerminationUnknown"))
    checks.require(consistent, f"interrupted start settled {interrupted} with VM {after}")
    if after in ("Running", "TerminationUnknown"):
        checks.require(body("stop-4-op")["state"] == "succeeded"
                       and body("inspect-final")["observedState"] == "Stopped",
                       f"an explicit stop resolves {after}")

    # Removal, volume survival, no residual workers or pending operations.
    checks.require(body("delete-op")["state"] == "succeeded", "VM removed")
    checks.require('"cache"' in json.dumps(body("volumes")), "volume survives")
    checks.require((evidence / "workers-after.txt").read_text().strip() == "", "no worker process remains")
    db = sqlite3.connect(evidence / "state.sqlite3")
    pending = db.execute("select count(*) from operations where state in ('pending','running')").fetchone()[0]
    checks.require(pending == 0, f"no pending operation ({pending})")
    runs = db.execute("select count(*) from runs where vm_id=?", (vm,)).fetchone()[0]
    unconfirmed = db.execute("select count(*) from runs where termination_confirmed_at is null").fetchone()[0]
    checks.require(unconfirmed == 0, "every run's termination is confirmed")
    leases = db.execute("select count(*) from leases where released_at is null").fetchone()[0]
    reservations = db.execute("select count(*) from reservations where released_at is null").fetchone()[0]
    checks.require(leases == 0 and reservations == 0, "no lease or reservation left")
    print(f"W07B2 validation passed: {checks.count} checks ({runs} runs; interrupted start: "
          f"{interrupted['state']} {interrupted.get('errorCode') or ''}, VM {after})")


if __name__ == "__main__":
    main()
