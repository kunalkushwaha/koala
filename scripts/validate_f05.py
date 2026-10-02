#!/usr/bin/env python3
import json
import pathlib
import sys


def fail(message: str) -> None:
    raise SystemExit(f"F05 validation failed: {message}")


def main() -> None:
    if len(sys.argv) != 3:
        fail("usage: validate_f05.py REPORT ENOSPC_EVIDENCE")
    report = json.loads(pathlib.Path(sys.argv[1]).read_text())
    pressure = json.loads(pathlib.Path(sys.argv[2]).read_text())
    if report["schemaVersion"] != 1 or report["filesystem"] != "apfs":
        fail("schema/filesystem")
    if report["templateSHA256Before"] != report["templateSHA256After"]:
        fail("template changed")
    preparations = report["preparations"]
    if len(preparations) != 6:
        fail("expected three strategies at two capacities")
    expected = {(strategy, capacity) for strategy in ("clone", "sparseCopy", "format") for capacity in (1 << 30, 8 << 30)}
    actual = {(item["strategy"], item["capacityBytes"]) for item in preparations}
    if actual != expected:
        fail("strategy/capacity matrix")
    if any(item["disk"]["logicalBytes"] < item["capacityBytes"] for item in preparations):
        fail("logical capacity")
    if any(item["disk"]["allocatedBytes"] >= item["disk"]["logicalBytes"] for item in preparations):
        fail("disk is not sparse")
    boots = report["bootResults"]
    if len(boots) != 3 or not all(item["booted"] for item in boots):
        fail("creation path boot matrix")
    if len({item["filesystemUUID"] for item in boots}) != 3:
        fail("filesystem UUIDs are not unique")
    clone = next(item for item in boots if item["strategy"] == "clone")
    if report["cloneSecondBootMarker"] != clone["marker"]:
        fail("clone persistence")
    growth = report["cloneGrowth"]
    if growth["cloneCount"] != 8 or growth["bytesOverwrittenPerClone"] != 16 << 20:
        fail("clone growth workload")
    if growth["cowWriteVolumeGrowthBytes"] == 0:
        fail("COW writes did not consume APFS space")
    if "volume availability" not in growth["accountingRule"]:
        fail("clone accounting rule")
    if not report["guestENOSPCObserved"] or report["guestENOSPCExitCode"] == 0:
        fail("guest ENOSPC")
    if not report["guestENOSPCRecoveryMarker"].startswith("guest-full-"):
        fail("guest ENOSPC recovery marker")
    if not report["corruptDiskRejected"] or not report["cleanupRetryable"]:
        fail("corruption/cleanup")
    failure = pressure["failure"]
    retry = pressure["retry"]
    if failure["code"] != "host-space-exhausted" or not failure["retryable"]:
        fail("typed host ENOSPC")
    if failure["destinationExists"] or failure["stagingExists"]:
        fail("failed publication leaked output/staging")
    if retry["status"] != "ok" or not retry["destinationExists"] or retry["stagingExists"]:
        fail("retry publication")
    if pressure["sentinelSHA256Before"] != pressure["sentinelSHA256After"]:
        fail("persistent sentinel changed")
    if not pressure["imageDetached"]:
        fail("disposable APFS image was not detached")
    print(json.dumps({"status": "ok", "checks": 26}))


if __name__ == "__main__":
    main()
