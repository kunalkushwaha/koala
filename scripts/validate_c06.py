#!/usr/bin/env python3
"""Independently validate C06 provider/helper evidence."""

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


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_c06.py EVIDENCE", file=sys.stderr); return 2
    root = Path(sys.argv[1]).resolve(); checks = Checks()
    report = json.loads((root / "report.json").read_text())
    checks.require(report["schemaVersion"] == 1, "report schema changed")
    for key in (
        "activationBeforeTraffic", "malformedFrameDenied", "suspendResumeAcknowledged",
        "aggregateQuotaRejected", "unsupportedGrantRejected", "staleHandleRejected",
        "runReuseRejected", "helperFailureContained", "workerLossRevoked",
        "packetAuthorityRevoked", "protocolViolationRevoked", "descriptorCanaryAbsent",
        "reservationsReleased",
    ):
        checks.require(report[key] is True, f"provider invariant failed: {key}")
    second = report["finalSecond"]
    checks.require(second["phase"] == "active" and second["helperAlive"] is True,
                   "unrelated dedicated session failed")
    checks.require(second["runId"] == "run-b" and second["lastSequence"] == 1,
                   "event identity/sequence changed")
    checks.require(report["firstPID"] != report["secondPID"],
                   "sessions shared a helper process")

    helper = root / "bin/KoalaNet.app/Contents/MacOS/koala-net"  # C06A
    checks.require(helper.is_file() and os.access(helper, os.X_OK), "helper is not executable")
    checks.require(not helper.is_symlink(), "helper is a symlink")
    diagnostics = sorted((root / "work/diagnostics").glob("*.stderr.log"))
    checks.require(len(diagnostics) == 3, "unexpected helper diagnostic count")
    malicious = sorted((root / "work/malicious-diagnostics").glob("*.stderr.log"))
    checks.require(len(malicious) == 1 and malicious[0].stat().st_size == 0,
                   "malicious-helper diagnostic handling changed")
    for path in diagnostics:
        checks.require(stat.S_IMODE(path.stat().st_mode) == 0o600,
                       f"unsafe diagnostic mode: {path.name}")
        text = path.read_text()
        checks.require(path.stat().st_size < 2048, f"unbounded helper diagnostics: {path.name}")
        checks.require(not text or all("use of closed network connection" in line
                                      for line in text.splitlines()),
                       f"unexpected helper failure: {path.name}")
    checks.require((root / "fixture.stderr").stat().st_size == 0, "fixture emitted stderr")
    checks.require("ok  " in (root / "go-test.txt").read_text(), "Go tests did not run")
    checks.require("Test run with" in (root / "swift-test.txt").read_text(),
                   "Swift tests did not run")
    print(f"C06 validation passed: {checks.count} checks")
    return 0


if __name__ == "__main__": raise SystemExit(main())
