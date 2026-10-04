#!/usr/bin/env python3
"""Independently validate W03C2C2B1 volume-binding evidence."""

from __future__ import annotations

import base64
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


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_w03c2c2b1.py <evidence>", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    fixture = evidence / "fixture"
    report = json.loads((fixture / "report.json").read_text())
    plan = json.loads(Path(report["planPath"]).read_text())
    checks = Checks()

    checks.require(report["schemaVersion"] == CURRENT_SCHEMA, "state schema changed")
    checks.require(report["planSchemaVersion"] == plan["schemaVersion"] == 3,
                   "volume launch plan is not v3")
    volumes = plan.get("volumeFilesystems", [])
    checks.require(len(volumes) == 1, "launch plan volume count differs")
    volume = volumes[0]
    checks.require(volume["path"] == report["planVolumePath"] == report["volumePath"],
                   "plan volume path differs from storage authority")
    checks.require(volume["destination"] == report["planVolumeDestination"] == "/data",
                   "plan destination differs")
    checks.require(volume["readOnly"] is report["planVolumeReadOnly"] is True,
                   "read-only volume flag differs")

    path = Path(report["volumePath"])
    status = path.stat()
    identity = report["planVolumeIdentity"]
    checks.require(path.is_file() and report["volumeExistsAfterCleanup"],
                   "named-volume file was removed")
    checks.require((status.st_dev, status.st_ino, status.st_size) ==
                   (identity["device"], identity["inode"], identity["sizeBytes"]),
                   "volume file identity differs")
    checks.require(stat.S_IMODE(status.st_mode) == 0o600,
                   "named-volume mode is not 0600")
    with path.open("rb") as source:
        source.seek(1024 + 56)
        checks.require(source.read(2) == b"\x53\xef", "named volume is not ext4")
        source.seek(report["markerOffset"])
        checks.require(source.read(len(base64.b64decode(report["markerBase64"]))) ==
                       base64.b64decode(report["markerBase64"]),
                       "named-volume marker was not retained")

    checks.require((report["attachmentsBeforeCleanup"],
                    report["liveLeasesBeforeCleanup"]) == (1, 1),
                   "attachment/run lease was not active before cleanup")
    checks.require((report["vmStateAfterCleanup"],
                    report["cleanupStateAfterCleanup"]) == ("Deleted", "done"),
                   "job cleanup did not complete")
    checks.require(report["privateDiskStateAfterCleanup"] == "deleted" and
                   report["privateDiskAbsent"], "private disk was retained")
    checks.require(report["volumeStateAfterCleanup"] == "ready" and
                   report["attachmentsAfterCleanup"] == 0 and
                   report["liveLeasesAfterCleanup"] == 0,
                   "named volume remained attached or leased")

    database = Path(report["stateDatabasePath"])
    db = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok" and
                       not db.execute("pragma foreign_key_check").fetchall(),
                       "state database integrity failed")
        checks.require(db.execute(
            "select observed_state from vms where id=?", (report["vmID"],)
        ).fetchone() == ("Deleted",), "durable VM state differs")
        checks.require(db.execute(
            "select state from cleanup_intents where vm_id=?", (report["vmID"],)
        ).fetchone() == ("done",), "durable cleanup state differs")
        checks.require(db.execute(
            "select state from disks where id=?", (report["privateDiskID"],)
        ).fetchone() == ("deleted",), "private disk row differs")
        checks.require(db.execute(
            "select kind,state,name from disks where id=?", (report["volumeID"],)
        ).fetchone() == ("volume", "ready", "data"), "named-volume row differs")
        checks.require(db.execute(
            "select count(*) from disk_attachments where disk_id=?", (report["volumeID"],)
        ).fetchone()[0] == 0, "durable attachment remains")
        checks.require(db.execute(
            "select count(*) from leases where disk_id=? and released_at is null",
            (report["volumeID"],)).fetchone()[0] == 0, "durable live lease remains")
        normalized = db.execute(
            "select normalized_json from vm_specs where vm_id=? and generation=1",
            (report["vmID"],)).fetchone()[0]
        checks.require('"name":"data"' in normalized and '"destination":"/data"' in normalized,
                       "accepted spec lost named-volume intent")
        checks.require(report["volumePath"] not in normalized,
                       "accepted spec contains a host volume path")
    finally:
        db.close()

    logs = {
        "ProductionVolumeTests.txt": "3 tests",
        "ProductionBackendTests.txt": "10 tests",
        "CatalogResolverTests.txt": "4 tests",
        "RuntimeResolverTests.txt": "11 tests",
        "WorkerVolumeTests.txt": "1 test",
        "ConfigurationVolumeTests.txt": "1 test",
        "CleanupVolumeTests.txt": "1 test",
    }
    for filename, count in logs.items():
        value = (evidence / filename).read_text()
        checks.require(count in value and "passed" in value,
                       f"focused evidence failed: {filename}")
    print(f"W03C2C2B1 evidence validation passed ({checks.count} checks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
