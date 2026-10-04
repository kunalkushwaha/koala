#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"C09D validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    r = json.loads((evidence / "case" / "scratch-reconcile.json").read_text())
    checks.require(r["leftoverRunID"] in r["beforeRecover"]
                   and r["liveRunID"] in r["beforeRecover"], "leftover and live scratch present")
    checks.require(r["afterRecover"] == [r["liveRunID"]],
                   "recovery removed only the leftover and kept the live run")
    checks.require(r["liveRootExistedDuringRun"], "live run's workload clone intact during run")
    checks.require(r["terminationConfirmed"] and r["afterTermination"] == [],
                   "scratch removed after confirmed termination")
    checks.require(r["operationState"] == "cancelled", "job cancelled")
    checks.require(os.listdir(r["scratchRoot"]) == [], "scratch root empty on disk")
    suite = evidence / "suite" / "scratch"
    checks.require(suite.is_dir() and os.listdir(suite) == [],
                   "lean and full success suite left no scratch")
    report = json.loads((evidence / "suite-report.json").read_text())
    checks.require({"lean", "full"} <= set(report), "suite ran lean and full jobs")
    print(f"C09D validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
