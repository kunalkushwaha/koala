#!/usr/bin/env python3
import argparse
import hashlib
import json
from pathlib import Path


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(f"F02 verification failed: {message}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    args = parser.parse_args()

    manifest = json.loads((args.artifacts / "manifest.json").read_text())
    report = json.loads((args.evidence / "report.json").read_text())
    require(report["schemaVersion"] == 1, "unexpected report schema")
    require(report["manifest"] == manifest, "report/runtime manifest drift")

    devices = report["devices"]
    require(devices["networkDeviceCount"] == 0, "network device present")
    require(devices["traditionalMemoryBalloon"], "memory balloon absent")
    require(devices["virtioSocket"] and devices["virtioConsole"], "control or serial device absent")
    require(
        devices["blockDevices"] == ["init-read-only", "base-read-only", "overlay-read-write"],
        "unexpected block-device roles",
    )

    marker = report["marker"]
    first = report["firstRun"]
    second = report["secondRun"]
    require(first["command"]["exitCode"] == 0, "first command failed")
    require(first["command"]["stdout"].strip() == marker, "first command did not create marker")
    require(second["command"]["exitCode"] == 0, "second command failed")
    require(second["command"]["stdout"].strip() == f"existing:{marker}", "marker did not persist")
    require(first["handshake"]["runID"] != second["handshake"]["runID"], "run ID was reused")
    require(first["handshake"]["nonce"] != second["handshake"]["nonce"], "nonce was reused")
    require(report["nonzeroExit"] == 17, "nonzero exit status was not preserved")
    require(report["incompatibleRuntimeRejected"], "incompatible protocol was accepted")
    require(report["neverReadyFailed"], "never-ready guest was not rejected")
    require(report["neverReadyTermination"] == "confirmedStopped", "forced teardown was uncertain")
    require(0 < report["serialTailBytes"] <= 64 * 1024, "serial tail is empty or unbounded")

    first_serial = (args.evidence / "first.serial.log").read_text(errors="replace")
    second_serial = (args.evidence / "second.serial.log").read_text(errors="replace")
    never_serial = (args.evidence / "never-ready.serial.log").read_text(errors="replace")
    for label, serial in (("first", first_serial), ("second", second_serial)):
        require("gRPC API serving on vsock" in serial, f"{label} guest never became ready")
        require("mounted filesystem" in serial and " ro " in serial, f"{label} base was not observed read-only")
        require("mounted filesystem" in serial and " r/w " in serial, f"{label} overlay was not observed writable")
        require("unmounting filesystem" in serial, f"{label} cleanup did not unmount disks")
    require("Kernel panic" in never_serial, "never-ready fixture did not fail at boot")
    require("gRPC API serving on vsock" not in never_serial, "never-ready fixture unexpectedly became ready")
    require(not (args.evidence / "never-ready-init.ext4").exists(), "failed guest retained disk ownership")

    file_hashes = {
        "kernelSHA256": sha256(args.artifacts / "vmlinux.container"),
        "initSHA256": sha256(args.artifacts / "init.ext4"),
        "baseSHA256": sha256(args.artifacts / "base.ext4"),
        "writableSHA256": sha256(args.artifacts / "writable.ext4"),
    }
    require(all(manifest[key] == value for key, value in file_hashes.items()), "runtime artifact hash mismatch")
    print(json.dumps({"status": "ok", "schemaVersion": 1, "checks": 22}, sort_keys=True))


if __name__ == "__main__":
    main()
