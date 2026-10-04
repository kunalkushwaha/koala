#!/usr/bin/env python3
"""Independent checks over C11 evidence: the real koala-manager executable."""
import json
import sqlite3
import sys
from pathlib import Path


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"C11 validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    api, cli = evidence / "api", evidence / "cli"

    def status(name): return int((api / f"{name}.status").read_text())
    def body(name): return json.loads((api / f"{name}.json").read_text())
    def code(name): return int((cli / f"{name}.exit").read_text())
    def out(name): return json.loads((cli / f"{name}.out").read_text())

    checks.require(status("system") == 200 and body("system")["serverBuild"] == "koala-manager",
                   "the manager serves /v1/system")
    checks.require(int((evidence / "second-manager.exit").read_text()) != 0,
                   "a second manager on the same state is refused")
    log = (evidence / "manager.log").read_text()
    checks.require(log.count("serving ") == 2 and "recovered 1 live runs" in log, f"restart re-adopted {log}")
    for name in ["images", "volumes"]:
        checks.require(status(name) == 200, f"{name} routes are mounted")
    checks.require(status("secret-missing") == 404, "secret routes are mounted")
    checks.require(code("create") == 0 and code("start") == 0, "CLI create and start --wait")
    first = out("inspect-1")
    checks.require(first["observedState"] == "Running" and first["mode"] == "environment"
                   and first["spec"]["image"]["kind"] == "catalog", "a full catalog VM is running")
    for name in ["exec-1", "exec-2"]:
        checks.require(status(name) == 202, f"{name} accepted")
        result = body(f"{name}-result")
        checks.require(result["state"] == "completed" and result["exitCode"] == 0,
                       f"{name} ran in the guest {result}")
    checks.require(int((evidence / "term.exit").read_text()) == 0, "SIGTERM exits cleanly")
    before, down = (evidence / "workers-across-restart.txt").read_text().splitlines()[:2]
    checks.require(before.strip() and before == down, "the worker outlived the manager")
    second = out("inspect-2")
    checks.require(second["observedState"] == "Running"
                   and second["currentRunId"] == first["currentRunId"], "the same run was re-adopted")
    checks.require(code("stop") == 0 and code("rm") == 0, "CLI stop and rm")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    db = sqlite3.connect(evidence / "state.sqlite3")
    checks.require(db.execute("select count(*) from operations where state in ('pending','running')")
                   .fetchone()[0] == 0, "no pending operation")
    checks.require(db.execute("select count(*) from runs where termination_confirmed_at is null")
                   .fetchone()[0] == 0, "every run confirmed")
    print(f"C11 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
