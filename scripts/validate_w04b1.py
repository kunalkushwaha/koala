#!/usr/bin/env python3
"""Independent checks over W04B1 evidence."""
import json
import re
import sys
from pathlib import Path

REQUIRED = ["hostTreesRoundTripThroughTheHelperExactly", "replacementPoliciesAndSymlinkedDestinations",
            "hostileSourcesAreRefusedBeforeStreaming", "hostileFramesAndCancelLeaveTheHostUntouched",
            "destinationsMustBeSelectableNames", "aKilledHelperLeavesOnlyTheExistingDestination"]


def require(value, message):
    if not value:
        raise SystemExit(f"W04B1 validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    checks = 0
    host = (evidence / "SafeHostTransferTests.txt").read_text()
    for name in REQUIRED:
        require(f"✔ Test {name}() passed" in host, f"{name} passed")
        checks += 1
    require(re.search(r"Test run with 6 tests .* passed", host), "host suite passed")
    checks += 1
    repeats = (evidence / "repeat-runs.txt").read_text().strip().splitlines()
    require(len(repeats) == 10 and all(re.search(r"6 tests .* passed", r) for r in repeats),
            "10 repeated host runs passed without hanging")
    checks += 1
    regression = (evidence / "w04a2a-regression.txt").read_text().strip().splitlines()
    agent = Path(regression[-1].strip())
    require(agent.is_dir() and "W04A2A validation passed" in (agent / "validator.stdout").read_text(),
            "agent regression validated")
    checks += 1
    for name in ["macos/results.json", "linux/overlay-root.json", "linux/tmpfs-root.json",
                 "linux/tmpfs-user.json"]:
        cases = {c["case"]: c for c in json.loads((agent / name).read_text())["cases"]}
        require(cases["receive-parent-moved"]["passed"], f"{name}: parent moved refused")
        checks += 1
    print(f"W04B1 validation passed: {checks} checks")


if __name__ == "__main__":
    main()
