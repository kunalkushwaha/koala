#!/usr/bin/env python3
"""Independently validate the phase-1 evidence index and budget decision."""

from __future__ import annotations

import hashlib
import json
import math
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class Checks:
    def __init__(self): self.count = 0
    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition: raise AssertionError(message)


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_f11.py EVIDENCE", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    checks = Checks()
    index = load(evidence / "evidence-index.json")
    samples = load(evidence / "budget-samples.json")
    report = load(evidence / "gate-report.json")
    budgets = load(ROOT / "docs/contracts/performance-budgets.json")

    checks.require(index["schemaVersion"] == 1 and len(index["tasks"]) == 10,
                   "evidence index must cover F01-F10")
    for expected, task in zip((f"F{i:02d}" for i in range(1, 11)), index["tasks"]):
        checks.require(task["task"] == expected and task["status"] == "Complete",
                       f"{expected} is not complete")
        checks.require(len(task["commit"]) == 40 and subprocess.run(
            ["git", "cat-file", "-e", f"{task['commit']}^{{commit}}"], cwd=ROOT).returncode == 0,
            f"{expected} commit is absent")
        for item in [task["taskRecord"], *task["primaryEvidence"]]:
            path = ROOT / item["path"]
            checks.require(path.is_file() and path.stat().st_size == item["sizeBytes"]
                           and digest(path) == item["sha256"],
                           f"source digest drift: {item['path']}")

    checks.require(len(index["validators"]) == 11, "prerequisite validator set is incomplete")
    validator_content = {}
    for item in index["validators"]:
        path = ROOT / item["path"]
        checks.require(path.is_file() and path.stat().st_size == item["sizeBytes"]
                       and digest(path) == item["sha256"],
                       f"validator digest drift: {item['path']}")
        validator_content[path.name] = path.read_text(encoding="utf-8")
    checks.require("validation passed" in validator_content["f01.txt"], "F01 validator failed")
    checks.require("validation passed: 74 checks" in validator_content["f09.json"],
                   "F09 validator failed")
    for name in ("f02.json", "f03-crash.json", "f03-session.json", "f04.json",
                 "f05.json", "f10.json"):
        checks.require(load(evidence / "validators" / name)["status"] == "ok",
                       f"{name} validator failed")
    for name in ("f06.json", "f07.json", "f08.json"):
        checks.require(load(evidence / "validators" / name)["status"] == "passed",
                       f"{name} validator failed")

    checks.require(report["decision"] == "go" and not report["blockers"],
                   "phase-1 gate did not pass")
    checks.require(all(report["gates"].values()), "one or more hard gates failed")
    checks.require(report["budgetsSHA256"] == digest(
        ROOT / "docs/contracts/performance-budgets.json"), "budget digest drift")
    checks.require(report["performanceBudgetStatus"] ==
                   "selected-pending-production-acceptance", "release status overstated")

    checks.require(budgets["profiles"]["lean"] == {
        "vcpus": 1, "memoryMiB": 256, "diskMiB": 1024,
        "readiness": "guest-agent ready and bounded /bin/true exec succeeds"},
        "lean defaults changed")
    checks.require(budgets["profiles"]["full"] == {
        "vcpus": 2, "memoryMiB": 1024, "diskMiB": 8192,
        "readiness": "guest-agent, systemd and Docker active"},
        "full defaults changed")
    admission = budgets["admission"]
    checks.require(admission["networkHelperPlacement"] == "dedicated-per-vm",
                   "dedicated helper selection changed")
    checks.require(admission["memory"]["balloonCreditAllowed"] is False,
                   "balloon admission credit enabled")
    checks.require(admission["memory"]["hostReserveMinimumMiB"] == 4096
                   and admission["memory"]["hostReservePercent"] == 20,
                   "host memory reserve changed")
    checks.require(admission["disk"] == {
        "hostReserveMinimumMiB": 2048, "hostReservePercent": 2,
        "activeJobGrowthMiB": 256, "persistentGrowthMiB": 1024},
        "host disk reserve changed")

    release = budgets["releaseAcceptance"]
    checks.require(release["owner"] == "R03" and release["percentileMethod"] == "nearest-rank"
                   and release["leanWarmSequentialTrials"] == 20
                   and release["fullWarmSequentialTrials"] == 10,
                   "release sampling contract changed")
    checks.require(samples["classification"] == "phase-1-feasibility-basis"
                   and samples["releaseAcceptanceOwner"] == "R03",
                   "phase-1 samples misclassified")

    values = report["feasibilityMargins"]
    ceilings = budgets["budgets"]
    checks.require(values["leanSingleReadinessObservedMilliseconds"]
                   <= ceilings["leanWarmReadinessP95Milliseconds"], "lean start lacks margin")
    checks.require(values["lean32ReadinessObservedMilliseconds"]
                   <= ceilings["lean32GroupReadinessMilliseconds"], "32-VM start lacks margin")
    checks.require(values["lean32TeardownObservedMilliseconds"]
                   <= ceilings["lean32TeardownMilliseconds"], "32-VM teardown lacks margin")
    checks.require(values["lean32NetworkLatencyObservedMilliseconds"]
                   <= ceilings["leanNetworkRequestP95Milliseconds"], "network latency lacks margin")
    checks.require(values["lean32NetworkThroughputObservedMegabitsPerSecond"]
                   >= ceilings["leanNetworkAggregateMinimumMegabitsPerSecond"],
                   "network throughput lacks margin")
    checks.require(values["diskCloneMaximumObservedMilliseconds"]
                   <= ceilings["diskCloneP95Milliseconds"], "disk clone lacks margin")
    checks.require(values["fullDefaultReadinessMaximumObservedMilliseconds"]
                   <= ceilings["fullWarmReadinessP95Milliseconds"], "full start lacks margin")
    topology = samples["finalSandboxTopology"]
    checks.require(topology["samplesWithAllRoles"] >= 1, "final topology was not observed")
    overhead_mib = topology["maximumSimultaneousPhysicalFootprintBytes"] / (1024 * 1024)
    checks.require(overhead_mib <= admission["memory"]["leanPerVMOverheadMiB"],
                   f"final topology {overhead_mib:.2f} MiB exceeds lean overhead envelope")
    checks.require(256 + admission["memory"]["leanPerVMOverheadMiB"]
                   == ceilings["leanIdleAttributableMiB"], "lean footprint envelope inconsistent")
    checks.require(1024 + admission["memory"]["fullPerVMOverheadMiB"]
                   == ceilings["fullIdleAttributableMiB"], "full footprint envelope inconsistent")
    checks.require(budgets["density"] == {"leanVMs": 32, "fullVMs": 8},
                   "density targets changed")
    checks.require(ceilings == {
        "diskCloneP95Milliseconds": 25,
        "fullGracefulStopP95Milliseconds": 5000,
        "fullIdleAttributableMiB": 1280,
        "fullWarmReadinessP95Milliseconds": 1000,
        "lean32GroupReadinessMilliseconds": 35000,
        "lean32TeardownMilliseconds": 1000,
        "leanIdleAttributableMiB": 448,
        "leanNetworkAggregateMinimumMegabitsPerSecond": 300,
        "leanNetworkRequestP95Milliseconds": 10,
        "leanSingleStopP95Milliseconds": 250,
        "leanWarmReadinessP95Milliseconds": 1500,
    }, "release ceilings changed")
    checks.require(math.isclose(samples["diskClone"][0]["milliseconds"], 8.6375),
                   "raw disk timing was rounded or changed")

    result = {"schemaVersion": 1, "status": "ok", "checks": checks.count,
              "gateReportSHA256": digest(evidence / "gate-report.json")}
    (evidence / "validation.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (AssertionError, KeyError, ValueError) as error:
        print(f"F11 validation failed: {error}", file=sys.stderr)
        raise SystemExit(1)
