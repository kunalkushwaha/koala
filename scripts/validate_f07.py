#!/usr/bin/env python3
import json
import math
import pathlib
import sys


def require(condition: bool, message: str, checks: list[str]) -> None:
    if not condition:
        raise SystemExit(f"F07 validation failed: {message}")
    checks.append(message)


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: validate_f07.py EVIDENCE_DIR")
    root = pathlib.Path(sys.argv[1])
    report = json.loads((root / "report.json").read_text())
    checks: list[str] = []
    require(report["schemaVersion"] == 1, "report schema is 1", checks)
    require(report["requestedSizes"] == [1, 4, 8, 16, 32], "full size matrix requested", checks)
    require(report["configuredGuestMemoryBytes"] == 256 << 20, "equal guest memory recorded", checks)
    require(report["flowLimitPerSession"] == 8, "equal bounded flow quota recorded", checks)
    expected = {(layout, count, repetition)
                for layout in ("dedicated", "shared")
                for count in (1, 4, 8, 16, 32)
                for repetition in range(1, 4 if count == 4 else 2)}
    samples = {(sample["layout"], sample["sessionCount"], sample["repetition"]): sample
               for sample in report["samples"]}
    require(set(samples) == expected, "both layouts include every size and variance repetition", checks)
    for key, sample in samples.items():
        if sample.get("skippedReason"):
            needed = sample["sessionCount"] * report["perGuestAdmissionBytes"] + report["hostReserveBytes"]
            require(needed > report["physicalMemoryBytes"], f"{key} skip is capacity justified", checks)
            continue
        for field in ("startupMilliseconds", "teardownMilliseconds",
                      "latencyMillisecondsPerRequest", "throughputMegabitsPerSecond"):
            value = sample.get(field)
            require(isinstance(value, (int, float)) and math.isfinite(value) and value > 0,
                    f"{key} has positive {field}", checks)
        require(sample["helpersReaped"] is True, f"{key} reaped helpers", checks)
        require(sample["frameworkReturnedToBaseline"] is True,
                f"{key} framework processes returned to baseline", checks)
        idle, active = sample["idle"], sample["active"]
        expected_helpers = sample["sessionCount"] if sample["layout"] == "dedicated" else 1
        require(idle["helperCount"] == expected_helpers, f"{key} helper count matches layout", checks)
        require(active["helperCount"] == expected_helpers, f"{key} active helper count matches layout", checks)
        require(idle["frameworkProcessCount"] > 0, f"{key} framework processes measured", checks)
        require(idle["helperPhysicalFootprintBytes"] > 0, f"{key} idle helper footprint measured", checks)
        require(active["helperPhysicalFootprintBytes"] > 0, f"{key} active helper footprint measured", checks)
        require("not summed" in active["sharedBytesAggregation"], f"{key} shared memory accounting explicit", checks)
    for layout in ("dedicated", "shared"):
        rows = [item for item in report["containment"] if item["layout"] == layout]
        require(len(rows) == 1, f"{layout} containment record present", checks)
        row = rows[0]
        require(row["sessionCount"] == 4, f"{layout} containment uses four sessions", checks)
        require(row["malformedTrafficContained"], f"{layout} malformed traffic contained", checks)
        require(row["flowQuotaContained"], f"{layout} flow quota contained", checks)
        require(row["logicalCloseContained"], f"{layout} logical close contained", checks)
        require(row["helperCrashAffectedSessions"] == row["expectedCrashAffectedSessions"],
                f"{layout} helper crash matches declared blast radius", checks)
        require(row["vmControlResponsiveAfterCrash"], f"{layout} VM control survived helper crash", checks)
        require(not row["crossSessionEventLeak"], f"{layout} has no cross-session event identity leak", checks)
    require(report["selectedLayout"] == "dedicated", "dedicated layout selected", checks)
    require(report["boundedPoolRequired"] is False, "bounded pool not required", checks)
    for field in ("runtimeManifestSHA256", "dedicatedHelperSHA256", "sharedHelperSHA256"):
        require(len(report[field]) == 64, f"{field} recorded", checks)
    print(json.dumps({"status": "passed", "count": len(checks), "checks": checks}, indent=2))


if __name__ == "__main__":
    main()
