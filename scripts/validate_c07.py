#!/usr/bin/env python3
"""Independently validate C07 production worker evidence."""

from __future__ import annotations

import json
import os
import stat
import sys
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, value: bool, message: str):
        self.count += 1
        if not value: raise AssertionError(message)


def instance(path: Path) -> dict:
    value = json.loads(path.read_text())
    return value.get("instance", value)


def main() -> int:
    if len(sys.argv) != 5:
        print("usage: validate_c07.py EVIDENCE F02 F08 ROOT", file=sys.stderr)
        return 2
    evidence, f02, f08, root = map(lambda value: Path(value).resolve(), sys.argv[1:])
    checks = Checks()
    report = json.loads((evidence / "report.json").read_text())
    checks.require(report["schemaVersion"] == 1, "report schema changed")
    runs = report["runs"]
    checks.require(len(runs) == 4, "expected two runs per profile")
    expected = {
        "lean": instance(root / "docs/contracts/fixtures/manifests/valid/runtime-lean.json"),
        "full": instance(root / "docs/contracts/fixtures/manifests/valid/runtime-full.json"),
    }
    for profile in ("lean", "full"):
        selected = sorted((r for r in runs if r["profile"] == profile), key=lambda r: r["iteration"])
        checks.require([r["iteration"] for r in selected] == [1, 2], f"{profile} iterations missing")
        for run in selected:
            checks.require(run["runtimeDigest"] == expected[profile]["runtimeDigest"],
                           f"{profile} runtime identity changed")
            checks.require(run["ready"] is True and run["serialBytes"] > 0,
                           f"{profile} was not ready with early serial evidence")
            checks.require(run["serialBytes"] <= 64 * 1024,
                           f"{profile} serial tail exceeded bound")
            checks.require(run["journalHighWater"] >= 2,
                           f"{profile} lifecycle was not journaled")
            termination = run["termination"]
            checks.require(termination["confirmed"] is True,
                           f"{profile} termination was not confirmed")
            checks.require(termination["observedState"] in ("stopped", "absent"),
                           f"{profile} terminal state not observed")
            checks.require(termination["forced"] is (run["iteration"] == 2),
                           f"{profile} stop mode changed")
    for key in ("invalidRuntimeRejected", "reconnectAuthenticated", "replayRejected",
                "journalRecovered", "serialFloodBounded"):
        checks.require(report[key] is True, f"worker invariant failed: {key}")
    checks.require((evidence / "fixture.stderr").stat().st_size == 0,
                   "fixture emitted stderr")
    checks.require("com.apple.security.virtualization" in
                   (evidence / "entitlements.plist").read_text(),
                   "signed fixture lacks virtualization entitlement")
    checks.require("Test run with" in (evidence / "swift-test.txt").read_text(),
                   "Swift tests did not run")

    lean_manifest = instance(f02 / "manifest.json")
    full_manifest = instance(f08 / "manifest.json")
    checks.require(lean_manifest["adapterCommit"] == expected["lean"]["upstreamAdapter"]["commit"],
                   "lean adapter identity differs from frozen runtime")
    checks.require(full_manifest["adapterCommit"] == expected["full"]["upstreamAdapter"]["commit"],
                   "full adapter identity differs from frozen runtime")
    checks.require(full_manifest["deviceProfileMajor"] == expected["full"]["deviceProfileMajor"],
                   "full device profile differs from frozen runtime")
    checks.require((f02 / "vmlinux.container").stat().st_size ==
                   next(a["sizeBytes"] for a in expected["lean"]["artifacts"] if a["role"] == "kernel"),
                   "lean kernel size differs from frozen runtime")
    checks.require((f08 / "root-8192.ext4").stat().st_size ==
                   next(a["sizeBytes"] for a in expected["full"]["artifacts"] if a["role"] == "root-filesystem"),
                   "full root size differs from frozen runtime")

    journals = sorted((evidence / "work").glob("*-[12]/events.jsonl"))
    checks.require(len(journals) == 4, "unexpected journal count")
    for path in journals:
        checks.require(stat.S_IMODE(path.stat().st_mode) == 0o600,
                       f"unsafe journal mode: {path}")
        records = [json.loads(line) for line in path.read_text().splitlines()]
        checks.require([r["sequence"] for r in records] == list(range(1, len(records) + 1)),
                       f"noncontiguous journal: {path}")
        kinds = [r["kind"] for r in records]
        checks.require("serial-observed" in kinds and
                       kinds.index("serial-observed") < kinds.index("ready"),
                       f"serial was not observed before readiness: {path}")
        checks.require(records[-1]["kind"] == "stopped", f"journal lacks stopped record: {path}")
        checks.require(len({r["runId"] for r in records}) == 1 and
                       len({r["workerInstanceId"] for r in records}) == 1,
                       f"journal identity changed: {path}")
    print(f"C07 validation passed: {checks.count} checks")
    return 0


if __name__ == "__main__": raise SystemExit(main())
