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
            raise SystemExit(f"W05B2 validation failed: {message}")


EXPECTED = [
    ("start-1", "started:Running", "Running"),
    ("write-marker", "completed:0", "Running"),
    ("stop-1", "stopped:Stopped", "Stopped"),
    ("restart-revalidated", "started:Running", "Running"),
    ("read-marker", "completed:0", "Running"),
    ("plant-links", "completed:0", "Running"),
    ("stop-2", "stopped:Stopped", "Stopped"),
    ("start-after-swap", "GRANT_REQUIRED", "Stopped"),
    ("start-after-restore", "started:Running", "Running"),
    ("write-disk-marker", "completed:0", "Running"),
]


def main():
    evidence = Path(sys.argv[1])
    report = json.loads((evidence / "case" / "share-lifecycle.json").read_text())
    checks = Checks()
    steps = [(s["name"], s["outcome"], s["vmState"]) for s in report["steps"]]
    checks.require(steps[:len(EXPECTED)] == EXPECTED, f"lifecycle sequence {steps[:len(EXPECTED)]}")
    killed, unconfirmed, recover, after = steps[len(EXPECTED):len(EXPECTED) + 4]
    tail = steps[len(EXPECTED) + 4:]
    checks.require(killed[0] == "worker-killed" and killed[1].endswith("gone:true"),
                   "worker process really killed")
    checks.require(unconfirmed[0] == "start-while-unconfirmed"
                   and unconfirmed[1].startswith("refused:") and unconfirmed[2] == "Running",
                   "no new run while the killed run is unconfirmed")
    checks.require(recover[0] == "recover" and recover[1] == "Failed:-" and recover[2] == "Failed",
                   "recovery confirmed absence")
    # C09E: once recovery confirmed the crash and released its ownership,
    # the persistent VM starts again with its share revalidated.
    checks.require(after[0] == "start-after-recover" and after[1] == "started:Running",
                   f"confirmed-failed VM restarts {after}")
    checks.require([t[:2] for t in tail] == [("read-after-recover", "completed:0"),
                                             ("stop-after-recover", "stopped:Stopped")],
                   f"restarted run reads its data and stops {tail}")
    checks.require(len(report["runIDs"]) == 4 and len(set(report["runIDs"])) == 4,
                   "exactly four distinct runs started")
    checks.require(report["diskReadbackAfterRecover"] == report["diskMarker"] + "\n",
                   "the private disk survived the crash")
    checks.require(report["shareReadbackAfterRecover"] == report["marker"] + "\n",
                   "the share data survived the crash")
    checks.require(report["readback"] == report["marker"] + "\n", "restart preserved RW data")
    checks.require(report["markerAfterCrash"] == report["marker"] + "\n", "crash preserved RW data")

    share = Path(report["sharePath"])
    entries = {name: os.lstat(share / name) for name in os.listdir(share)}
    links = {name for name in entries if os.path.islink(share / name)}
    checks.require({"abs-large", "rel-large", "root-link"} <= links, "guest links stored as links")
    checks.require(os.path.islink(share / "nested" / "loop"), "nested loop is a link")
    inspection = report["inspection"]
    allocation = inspection["allocation"]
    checks.require(allocation["symbolicLinks"] == 4 and allocation["regularFiles"] == 2
                   and allocation["directories"] == 2 and not allocation["truncated"],
                   f"no-follow walk counts {allocation}")
    checks.require(allocation["allocatedBytes"] < report["outsideBytes"] // 4,
                   "outside file never counted through guest links")
    checks.require(os.path.getsize(report["outsidePath"]) == report["outsideBytes"],
                   "outside file unchanged")
    checks.require(inspection["countsTowardDiskLimit"] is False
                   and inspection["grant"]["diskAccounting"] == "excluded"
                   and inspection["grant"]["hostTrust"] == "untrusted-output"
                   and inspection["grant"]["access"] == "RW", "inspection reporting")
    print(f"W05B2 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
