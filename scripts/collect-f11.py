#!/usr/bin/env python3
"""Collect normalized phase-1 evidence and derive the F11 gate decision."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
from datetime import datetime, timezone
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def command(*arguments: str) -> str:
    return subprocess.run(arguments, check=True, text=True, capture_output=True).stdout.strip()


def write(path: Path, value) -> None:
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def task_commit(task: str) -> str:
    return command("git", "log", "-1", "--format=%H", "--", f"docs/tasks/{task}.md")


def record(path: Path) -> dict:
    relative = path.relative_to(ROOT)
    return {"path": str(relative), "sha256": sha256(path), "sizeBytes": path.stat().st_size}


def filesystem_identity(path: Path) -> tuple[str, str, str]:
    fields = command("df", "-P", str(path)).splitlines()[-1].split()
    device, mount_point = fields[0], fields[-1]
    for line in command("mount").splitlines():
        prefix = f"{device} on {mount_point} ("
        if line.startswith(prefix):
            return device, mount_point, line[len(prefix):].split(",", 1)[0]
    raise ValueError(f"cannot determine filesystem type for {device} on {mount_point}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--topology", type=Path, required=True)
    parser.add_argument("--f09", type=Path, required=True)
    parser.add_argument("--f10", type=Path, required=True)
    args = parser.parse_args()
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)

    sources = {
        "F01": [ROOT / "config/toolchains.json", ROOT / ".artifacts/f01/manifests/host.json"],
        "F02": [ROOT / ".artifacts/f02/evidence/report.json"],
        "F03": [
            ROOT / ".artifacts/f03/evidence/crash-47c6fd50-44af-4bbb-84d2-e3e7830e77ef/crash-report.json",
            ROOT / ".artifacts/f03/evidence/session-470d8d5a-2b65-4d3b-9dbe-27f9515cd615/session-report.json",
        ],
        "F04": [ROOT / f".artifacts/f04/evidence/20261002T041653Z/run-{run}/report.json" for run in (1, 2, 3)],
        "F05": [
            ROOT / ".artifacts/f05/evidence/vm-20261002T043351Z/report.json",
            ROOT / ".artifacts/f05/evidence/vm-20261002T043351Z/enospc-evidence.json",
        ],
        "F06": [ROOT / ".artifacts/f06/evidence/20261002T051331Z/report.json"],
        "F07": [ROOT / ".artifacts/f07/evidence/20261002T054142Z/report.json"],
        "F08": [ROOT / ".artifacts/f08/evidence/20261002T074750Z/report.json"],
        "F09": [args.f09.resolve() / "report.json", args.topology.resolve()],
        "F10": [args.f10.resolve() / "report.json", ROOT / "docs/contracts/generated/contract-manifest.json"],
    }
    missing = [str(path) for paths in sources.values() for path in paths if not path.is_file()]
    if missing:
        raise FileNotFoundError("missing primary evidence: " + ", ".join(missing))

    index_tasks = []
    for task, paths in sources.items():
        task_doc = ROOT / f"docs/tasks/{task}.md"
        status = next(line.split(":", 1)[1].strip() for line in task_doc.read_text().splitlines()
                      if line.startswith("Status:"))
        index_tasks.append({
            "task": task,
            "status": status,
            "commit": task_commit(task),
            "taskRecord": record(task_doc),
            "primaryEvidence": [record(path) for path in paths],
        })
    validators = sorted((evidence / "validators").glob("*"))
    if len(validators) != 11:
        raise ValueError(f"expected 11 prerequisite validator outputs, found {len(validators)}")
    index = {"schemaVersion": 1, "tasks": index_tasks,
             "validators": [record(path) for path in validators]}
    write(evidence / "evidence-index.json", index)

    f02 = load(sources["F02"][0])
    f03_crash, f03_session = (load(path) for path in sources["F03"])
    f04 = [load(path) for path in sources["F04"]]
    f05 = load(sources["F05"][0])
    f06 = load(sources["F06"][0])
    f07 = load(sources["F07"][0])
    f08 = load(sources["F08"][0])
    f09 = load(sources["F09"][0])
    topology = load(args.topology)
    f10 = load(sources["F10"][0])
    budgets = load(ROOT / "docs/contracts/performance-budgets.json")

    dedicated = [sample for sample in f07["samples"] if sample["layout"] == "dedicated"]
    disk_clones = [{
        "logicalMiB": item["capacityBytes"] // (1024 * 1024),
        "milliseconds": item["elapsedNanoseconds"] / 1_000_000,
    } for item in f05["preparations"] if item["strategy"] == "clone"]
    lean_samples = [{key: item[key] for key in (
        "sessionCount", "repetition", "startupMilliseconds", "teardownMilliseconds",
        "latencyMillisecondsPerRequest", "throughputMegabitsPerSecond")}
        | {
            "idleHelperPhysicalFootprintBytes": item["idle"]["helperPhysicalFootprintBytes"],
            "idleFrameworkPhysicalFootprintBytes": item["idle"]["frameworkPhysicalFootprintBytes"],
        } for item in dedicated]
    samples = {
        "schemaVersion": 1,
        "classification": "phase-1-feasibility-basis",
        "releaseAcceptanceOwner": "R03",
        "diskClone": disk_clones,
        "leanDedicated": lean_samples,
        "fullBoot": [{key: item[key] for key in ("kind", "bootMilliseconds", "memoryMiB", "diskMiB")}
                     for item in f08["boots"]],
        "finalSandboxTopology": topology,
        "releaseSampleRequirements": budgets["releaseAcceptance"],
    }
    write(evidence / "budget-samples.json", samples)

    gates = {
        "leanGuest": f02["devices"]["traditionalMemoryBalloon"] and f02["neverReadyFailed"],
        "launchdCrash": f03_crash["status"] == "ok",
        "launchdLogout": f03_session["status"] == "ok",
        "balloonConservativeAdmission": all(
            "admission credit remains forbidden" in report["activeReclamationDecision"]
            and report["admissionBeforeBytes"] == report["admissionWhileGuestPausedBytes"]
            for report in f04),
        "sparseStorage": f05["filesystem"] == "apfs" and f05["guestENOSPCObserved"],
        "networkBoundary": f06["noGuestAdminAPI"] and f06["peerGrantRejected"],
        "dedicatedNetworkHelper": f07["selectedLayout"] == "dedicated",
        "fullProfile": f08["selectedDefaults"] == {"cpus": 2, "memoryMiB": 1024, "diskMiB": 8192},
        "sandboxBoundary": f09["sandboxMechanism"] == "Seatbelt-per-run"
            and f09["worker"]["sandboxed"] and f09["helperEOFRevoked"],
        "contracts": f10["status"] == "ok" and f10["checks"] >= 82,
        "finalTopologyObserved": topology["samplesWithAllRoles"] > 0,
    }

    lean_one = next(item for item in dedicated if item["sessionCount"] == 1)
    lean_32 = next(item for item in dedicated if item["sessionCount"] == 32)
    full_default_boots = [item for item in f08["boots"] if item["memoryMiB"] == 1024]
    feasibility_margins = {
        "leanSingleReadinessObservedMilliseconds": lean_one["startupMilliseconds"],
        "lean32ReadinessObservedMilliseconds": lean_32["startupMilliseconds"],
        "lean32TeardownObservedMilliseconds": lean_32["teardownMilliseconds"],
        "lean32NetworkLatencyObservedMilliseconds": lean_32["latencyMillisecondsPerRequest"],
        "lean32NetworkThroughputObservedMegabitsPerSecond": lean_32["throughputMegabitsPerSecond"],
        "diskCloneMaximumObservedMilliseconds": max(item["milliseconds"] for item in disk_clones),
        "fullDefaultReadinessMaximumObservedMilliseconds": max(item["bootMilliseconds"] for item in full_default_boots),
        "finalTopologyMaximumPhysicalFootprintMiB": topology[
            "maximumSimultaneousPhysicalFootprintBytes"] / (1024 * 1024),
    }
    report = {
        "schemaVersion": 1,
        "generatedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "decision": "go" if all(gates.values()) else "no-go",
        "blockers": [name for name, passed in gates.items() if not passed],
        "gates": gates,
        "performanceBudgetStatus": "selected-pending-production-acceptance",
        "budgetsSHA256": sha256(ROOT / "docs/contracts/performance-budgets.json"),
        "feasibilityMargins": feasibility_margins,
        "limitations": [
            "Phase-1 sample counts do not establish release p95 values.",
            "R03 must run the production sample counts and density comparison.",
            "F09 used ad-hoc signing; R02 owns distribution-identity validation.",
        ],
    }
    write(evidence / "gate-report.json", report)

    stat = shutil.disk_usage(ROOT)
    filesystem_device, mount_point, filesystem_type = filesystem_identity(ROOT)
    conditions = {
        "schemaVersion": 1,
        "architecture": platform.machine(),
        "macOS": command("sw_vers", "-productVersion"),
        "macOSBuild": command("sw_vers", "-buildVersion"),
        "model": command("sysctl", "-n", "machdep.cpu.brand_string"),
        "logicalCPUCount": os.cpu_count(),
        "physicalMemoryBytes": int(command("sysctl", "-n", "hw.memsize")),
        "filesystem": filesystem_type,
        "filesystemDevice": filesystem_device,
        "mountPoint": mount_point,
        "filesystemCapacityBytes": stat.total,
        "filesystemFreeBytes": stat.free,
        "power": command("pmset", "-g", "batt"),
    }
    write(evidence / "host-conditions.json", conditions)
    print(evidence)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
