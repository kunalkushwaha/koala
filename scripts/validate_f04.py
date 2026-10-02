#!/usr/bin/env python3
import json
import pathlib
import sys


def fail(message: str) -> None:
    raise SystemExit(f"F04 validation failed: {message}")


def main() -> None:
    if len(sys.argv) < 2:
        fail("usage: validate_f04.py REPORT [REPORT ...]")
    expected = [
        "boot-idle",
        "cache-filled",
        "balloon-inflated",
        "cache-released",
        "balloon-deflated",
    ]
    framework_seen = False
    checks = 0
    for raw in sys.argv[1:]:
        path = pathlib.Path(raw)
        report = json.loads(path.read_text())
        if report["schemaVersion"] != 1:
            fail(f"{path}: schema")
        if report["traditionalBalloonCount"] != 1:
            fail(f"{path}: traditional balloon count")
        if report["freePageReporting"] != "unsupported":
            fail(f"{path}: free-page reporting must be measured unsupported")
        if report["admissionBeforeBytes"] != report["admissionWhileGuestPausedBytes"]:
            fail(f"{path}: paused guest changed reservation")
        if not report["pausedGuestProbe"]:
            fail(f"{path}: paused guest probe missing")
        samples = report["samples"]
        if [sample["phase"] for sample in samples] != expected:
            fail(f"{path}: unexpected phase order")
        if samples[2]["balloonTargetBytes"] != report["inflatedTargetBytes"]:
            fail(f"{path}: inflate target")
        if samples[4]["balloonTargetBytes"] != report["configuredRAMBytes"]:
            fail(f"{path}: deflate target")
        boot_cache = samples[0]["guest"]["cacheBytes"]
        filled_cache = samples[1]["guest"]["cacheBytes"]
        released_cache = samples[3]["guest"]["cacheBytes"]
        if filled_cache < boot_cache + (128 << 20):
            fail(f"{path}: workload did not establish expected file cache")
        if released_cache > filled_cache - (128 << 20):
            fail(f"{path}: unlink/sync did not release expected file cache")
        if samples[3]["attributedPhysFootprintBytes"] >= samples[1]["attributedPhysFootprintBytes"]:
            fail(f"{path}: no host-attributed footprint reduction after reclamation")
        run_framework_seen = False
        for sample in samples:
            pids = [process["pid"] for process in sample["processes"]]
            if len(pids) != len(set(pids)):
                fail(f"{path}: duplicate process attribution")
            if not any(process["role"] == "worker" for process in sample["processes"]):
                fail(f"{path}: worker attribution missing")
            framework_seen |= any(
                process["role"] == "apple-virtualization-framework"
                for process in sample["processes"]
            )
            run_framework_seen |= any(
                process["role"] == "apple-virtualization-framework"
                for process in sample["processes"]
            )
            for process in sample["processes"]:
                if process["privateResidentBytes"] is None or process["sharedResidentBytes"] is None:
                    fail(f"{path}: private/shared process attribution unavailable")
            if sample["sharedBytesAggregation"] != "per-process-only; not summed as unique memory":
                fail(f"{path}: shared memory accounting rule")
            if sample["guest"] is not None and sample["guest"]["provenance"] != "guest-reported-untrusted":
                fail(f"{path}: guest provenance")
        if not run_framework_seen:
            fail(f"{path}: Apple Virtualization framework/XPC process missing")
        checks += 17
    if not framework_seen:
        fail("no Apple Virtualization framework/XPC process was attributed")
    print(json.dumps({"status": "ok", "runs": len(sys.argv) - 1, "checks": checks + 1}))


if __name__ == "__main__":
    main()
