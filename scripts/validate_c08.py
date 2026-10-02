#!/usr/bin/env python3
import hashlib
import json
import os
import pathlib
import sqlite3
import sys


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition, message):
        self.count += 1
        if not condition:
            raise AssertionError(message)


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def metric(report, name):
    return report["resourceReport"][name]


def digest(path):
    value = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_c08.py EVIDENCE REPO")
    evidence = pathlib.Path(sys.argv[1]).resolve()
    repo = pathlib.Path(sys.argv[2]).resolve()
    checks = Checks()
    report = load(evidence / "suite-report.json")
    suite = evidence / "work" / "suite"
    database = suite / "state" / "state.sqlite3"

    checks.require(report["attempted"] == 32, "fixture did not race 32 admissions")
    checks.require(report["admitted"] == 2 and report["rejected"] == 30,
                   "atomic admission boundary changed")
    checks.require(report["guestClaimUsedForAdmission"] is False,
                   "guest claim affected admission")
    with sqlite3.connect(database) as connection:
        rows = dict(connection.execute(
            "select kind,sum(bytes) from reservations where released_at is null group by kind"))
        checks.require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                       "SQLite integrity check failed")
        checks.require(connection.execute("select count(*) from runs where termination_confirmed_at is null").fetchone()[0] == 2,
                       "unexpected live run count")
        checks.require(connection.execute("select count(*) from vms").fetchone()[0] == 32,
                       "admission race lost VM records")
    checks.require(rows == {"guest_memory": 400, "host_overhead": 200, "disk_growth": 200},
                   "durable reservation totals differ from capacity decision")
    checks.require(report["reservations"]["guestMemoryBytes"] == rows["guest_memory"],
                   "reported guest reservation differs from SQLite")
    checks.require(report["reservations"]["hostOverheadBytes"] == rows["host_overhead"],
                   "reported overhead differs from SQLite")
    checks.require(report["reservations"]["diskGrowthBytes"] == rows["disk_growth"],
                   "reported growth differs from SQLite")

    clones = sorted((suite / "files").glob("clone-*.ext4"))
    checks.require(len(clones) == 8, "clone fixture count changed")
    logical = sum(path.stat().st_size for path in clones)
    allocated = sum(path.stat().st_blocks * 512 for path in clones)
    checks.require(logical == report["cloneLogicalBytes"] == 8 * 64 * 1024 * 1024,
                   "logical clone bytes are wrong")
    checks.require(allocated == report["cloneAllocatedBytes"],
                   "allocated clone bytes differ from stat")
    checks.require(allocated < logical // 100, "APFS sparse clones were charged at logical size")

    physical = int((evidence / "sysctl-hw-memsize.txt").read_text().strip())
    checks.require(report["host"]["physicalMemoryBytes"] == physical,
                   "host physical memory differs from sysctl")
    checks.require(report["host"]["availableMemoryBytes"] > 0,
                   "available host memory was not observed")
    checks.require(report["host"]["filesystemCapacityBytes"] > 0 and
                   report["host"]["filesystemAvailableBytes"] > 0,
                   "filesystem observation is unavailable")

    checks.require(metric(report, "configuredGuestMemory")["provenance"] == "configured",
                   "configured RAM provenance changed")
    checks.require(metric(report, "reservedHostOverhead")["provenance"] == "derivedReservation",
                   "overhead provenance changed")
    checks.require(metric(report, "guestReportedMemory")["provenance"] == "guestReportedUntrusted",
                   "guest metric is not explicitly untrusted")
    checks.require(metric(report, "guestReportedMemory")["value"] == 1,
                   "adversarial guest claim was rewritten")
    checks.require(report["currentProcess"]["physicalFootprint"]["provenance"] == "hostObserved",
                   "live process metric is not host observed")
    checks.require(report["mismatchedProcess"]["physicalFootprint"]["provenance"] == "unavailable",
                   "PID reuse did not become unavailable")
    checks.require("value" not in report["mismatchedProcess"]["physicalFootprint"],
                   "unavailable process metric was represented as zero")

    process = load(evidence / "process-report.json")
    rss_kib = int((evidence / "process-rss-kib.txt").read_text().strip())
    footprint = process["metrics"]["physicalFootprint"]["value"]
    checks.require(footprint > 0 and rss_kib > 0, "external process observations are empty")
    checks.require(process["metrics"]["physicalFootprint"]["provenance"] == "hostObserved",
                   "external process footprint provenance changed")
    checks.require(footprint < rss_kib * 1024 * 8 + 32 * 1024 * 1024,
                   "process footprint is implausible relative to ps RSS")

    before = load(evidence / "pressure-before.json")
    after = load(evidence / "pressure-after.json")
    checks.require(before["phase"] == "setup" and after["phase"] == "critical",
                   "pressure phase evidence is incomplete")
    checks.require(after["pressure"]["disk"] == "critical" and
                   after["pressure"]["overall"] == "critical",
                   "real disk pressure did not drive critical handling")
    checks.require(len(after["pressure"]["actions"]) == 1,
                   "critical pressure did not issue one bounded run action")
    checks.require(after["pressure"]["actions"][0]["result"] == "terminationUncertain",
                   "uncertain pressure result changed")
    checks.require(before["reservations"] == after["reservations"],
                   "uncertain pressure released durable reservations")
    checks.require(before["persistentDigest"] == after["persistentDigest"],
                   "persistent data digest changed under pressure")
    checks.require((evidence / "pressure-sentinel-before.sha256").read_text() ==
                   (evidence / "pressure-sentinel-after.sha256").read_text(),
                   "independent persistent sentinel digest changed")
    checks.require(after["sample"]["filesystemAvailableBytes"] <
                   before["sample"]["filesystemAvailableBytes"],
                   "isolated APFS pressure did not reduce available bytes")

    checks.require((repo / "docs/contracts/state.sql").read_bytes() ==
                   (repo / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes(),
                   "frozen state schema diverged")
    package = (repo / "Package.swift").read_text()
    checks.require("KoalaResources" in package and "KoalaResourcesFixture" in package,
                   "resource products are missing")
    task = (repo / "docs/tasks/C08.md").read_text()
    checks.require("Design gate: Passed" in task, "C08 design gate is not passed")
    checks.require("Status: Implement" in task or "Status: Test" in task or
                   "Status: Verify" in task or "Status: Review" in task or
                   "Status: Complete" in task, "C08 task stage is invalid")

    manifest_lines = (evidence / "sha256-manifest.txt").read_text().splitlines() if (evidence / "sha256-manifest.txt").exists() else []
    if manifest_lines:
        checks.require(all(len(line.split()[0]) == 64 for line in manifest_lines),
                       "evidence manifest contains an invalid digest")
    print(json.dumps({"status": "pass", "checks": checks.count}, sort_keys=True))


if __name__ == "__main__":
    main()
