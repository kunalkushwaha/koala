#!/usr/bin/env python3
"""Independently validate W03C2C2A signed-catalog materialization evidence."""

from __future__ import annotations

import hashlib
import json
import sqlite3
import stat
import sys
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition:
            raise AssertionError(message)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as source:
        while block := source.read(8 << 20):
            value.update(block)
    return "sha256:" + value.hexdigest()


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_w03c2c2a.py <evidence>", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    fixture = evidence / "fixture"
    artifact_root = fixture / "fixture"
    report = json.loads((fixture / "report.json").read_text())
    checks = Checks()
    checks.require(report["schemaVersion"] == CURRENT_SCHEMA, "state schema changed")
    for key in ("catalogDigest", "runtimeDigest", "rootDigest"):
        value = report[key]
        checks.require(value.startswith("sha256:") and len(value) == 71,
                       f"invalid {key}")

    source = Path(report["sourcePath"])
    retained = Path(report["retainedPath"])
    checks.require(source.is_file() and retained.is_file(), "retained evidence files missing")
    checks.require(source.stat().st_size == retained.stat().st_size == 256 * 1024 * 1024,
                   "catalog root capacity changed")
    checks.require(digest(source) == digest(retained) == report["rootDigest"],
                   "private root differs from signed source")
    checks.require((source.stat().st_dev, source.stat().st_ino) ==
                   (report["sourceDevice"], report["sourceInode"]),
                   "source identity report differs")
    checks.require((retained.stat().st_dev, retained.stat().st_ino) ==
                   (report["retainedDevice"], report["retainedInode"]),
                   "private-root identity report differs")
    checks.require(source.stat().st_ino != retained.stat().st_ino,
                   "private root aliases signed source")
    checks.require(stat.S_IMODE(retained.stat().st_mode) == report["retainedMode"] == 0o600,
                   "private root mode is not 0600")
    with retained.open("rb") as stream:
        stream.seek(1024 + 56)
        checks.require(stream.read(2) == b"\x53\xef", "private root is not ext4")
    checks.require(report["retainedStrategy"] in ("clone", "sparse-copy"),
                   "catalog root used blank formatting")

    retained_case = report["retained"]
    cleaned_case = report["cleaned"]
    checks.require((retained_case["vmState"], retained_case["diskState"],
                    retained_case["diskExists"]) == ("Stopped", "ready", True),
                   "retained materialization is not ready")
    checks.require(report["runtimeDigest"] in retained_case["vmSpecDigests"] and
                   report["rootDigest"] in retained_case["vmSpecDigests"],
                   "retained VM-spec pins are incomplete")
    checks.require((cleaned_case["vmState"], cleaned_case["diskState"],
                    cleaned_case["diskExists"], cleaned_case["vmSpecDigests"]) ==
                   ("Deleted", "deleted", False, []),
                   "W03B cleanup retained disk or VM-spec pins")
    checks.require(report["rootReferenceCount"] == 1,
                   "catalog-root pin count does not match retained VM")

    catalog_manifest = artifact_root / "catalogs" / "sha256" / \
        report["catalogDigest"].removeprefix("sha256:") / "manifest.json"
    runtime_manifest = artifact_root / "bundles" / "sha256" / \
        report["runtimeDigest"].removeprefix("sha256:") / "manifest.json"
    checks.require(digest(catalog_manifest) == report["catalogDigest"],
                   "catalog content address differs")
    catalog = json.loads(catalog_manifest.read_text())
    runtime = json.loads(runtime_manifest.read_text())
    roles = {item["role"]: item for item in runtime["artifacts"]}
    checks.require(catalog["profile"] == runtime["profileFamily"] == "full",
                   "catalog/runtime profile mismatch")
    checks.require(runtime["filesystemBuilder"] == catalog["runtimeFamily"] == "full-v1",
                   "runtime-family binding mismatch")
    checks.require(set(("kernel", "root-filesystem", "package-lock",
                        "control-base-filesystem", "control-writable-template")) <= set(roles),
                   "required full runtime roles missing")
    checks.require("sha256:" + roles["root-filesystem"]["sha256"] == report["rootDigest"],
                   "runtime root descriptor differs")
    checks.require(roles["package-lock"]["sha256"] ==
                   catalog["provenance"]["packageLockSHA256"],
                   "package-lock binding differs")

    database = artifact_root / "state" / "state.sqlite3"
    db = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok" and
                       not db.execute("pragma foreign_key_check").fetchall(),
                       "state database integrity failed")
        checks.require(db.execute(
            "select observed_state from vms where id=?", (retained_case["vmID"],)
        ).fetchone() == ("Stopped",), "retained VM state is not durable")
        checks.require(db.execute(
            "select observed_state,deleted_at is not null from vms where id=?",
            (cleaned_case["vmID"],)).fetchone() == ("Deleted", 1),
            "cleaned VM deletion is not durable")
        checks.require(db.execute(
            "select state from disks where id=?", (cleaned_case["diskID"],)
        ).fetchone() == ("deleted",), "cleaned disk deletion is not durable")
        checks.require(db.execute(
            "select count(*) from artifact_refs where digest=?",
            (report["rootDigest"],)).fetchone()[0] == 1,
            "raw catalog-root reference count differs")
        checks.require(db.execute(
            "select count(*) from artifact_refs where owner_kind='vm_spec' and owner_id=?",
            (f"{cleaned_case['vmID']}:1",)).fetchone()[0] == 0,
            "cleaned VM-spec references remain")
    finally:
        db.close()

    catalog_tests = (evidence / "CatalogEntryTests.txt").read_text()
    resolver_tests = (evidence / "CatalogResolverTests.txt").read_text()
    storage_tests = (evidence / "CatalogStorageTests.txt").read_text()
    checks.require("3 tests" in catalog_tests and "passed" in catalog_tests,
                   "catalog trust tests did not pass")
    checks.require("4 tests" in resolver_tests and "passed" in resolver_tests,
                   "catalog resolver tests did not pass")
    checks.require("2 tests" in storage_tests and "passed" in storage_tests,
                   "catalog storage tests did not pass")
    print(f"W03C2C2A evidence validation passed ({checks.count} checks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
