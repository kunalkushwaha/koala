#!/usr/bin/env python3
"""Independently validate C05 storage, recovery and ownership evidence."""

from __future__ import annotations

import json
import sqlite3
import stat
import sys
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, value: bool, message: str):
        self.count += 1
        if not value: raise AssertionError(message)


def load(path: Path): return json.loads(path.read_text())


def disk(report, state):
    matches = [item for item in report["disks"] if item["state"] == state]
    return matches[0] if matches else None


def integrity(database: Path, checks: Checks):
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        checks.require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                       f"integrity failed: {database}")
        checks.require(not list(connection.execute("PRAGMA foreign_key_check")),
                       f"foreign keys failed: {database}")
        return connection.execute(
            "SELECT count(*) FROM leases WHERE released_at IS NULL").fetchone()[0]
    finally: connection.close()


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_c05.py EVIDENCE", file=sys.stderr); return 2
    root = Path(sys.argv[1]).resolve(); work = root / "work"; checks = Checks()

    for checkpoint in ("disk-intent-recorded", "disk-staged", "disk-published"):
        report = load(root / f"create-{checkpoint}-recovered.json")
        ready = disk(report, "ready")
        checks.require(ready is not None and ready["liveLeaseCount"] == 0,
                       f"create recovery failed at {checkpoint}")
        checks.require(len(report["volumes"]["items"]) == 1,
                       f"recovered volume missing at {checkpoint}")
        checks.require(not any(name.startswith("staging/") for name in report["files"]),
                       f"staging leak at {checkpoint}")
        checks.require(integrity(work / f"create-{checkpoint}/state/state.sqlite3", checks) == 0,
                       f"preparation lease survived at {checkpoint}")

    for checkpoint in ("disk-delete-intent-recorded", "disk-trashed"):
        report = load(root / f"delete-{checkpoint}-recovered.json")
        deleted = disk(report, "deleted")
        checks.require(deleted is not None and deleted["liveLeaseCount"] == 0,
                       f"delete recovery failed at {checkpoint}")
        checks.require(not report["volumes"]["items"],
                       f"deleted volume listed at {checkpoint}")
        checks.require(not any(name.startswith("trash/") for name in report["files"]),
                       f"trash leak at {checkpoint}")
        checks.require(integrity(work / f"delete-{checkpoint}/state/state.sqlite3", checks) == 0,
                       f"deletion lease survived at {checkpoint}")

    for fault in ("clone", "uuid-update", "publish"):
        failure = load(root / f"fault-{fault}.json")
        report = load(root / f"fault-{fault}-recovered.json")
        checks.require("injected" in failure["error"], f"fault not observed: {fault}")
        checks.require(disk(report, "ready") is not None, f"fault recovery failed: {fault}")
    unlink_failure = load(root / "fault-unlink.json")
    unlink_report = load(root / "fault-unlink-recovered.json")
    checks.require("injected" in unlink_failure["error"], "unlink fault not observed")
    checks.require(disk(unlink_report, "deleted") is not None, "unlink recovery failed")

    lease = load(root / "scenario-lease.json")
    checks.require(all(lease[key] for key in
                       ("directLeaseHeld", "hardlinkRejected", "symlinkRejected")),
                   "path alias bypassed descriptor lease")
    checks.require(lease["identity"].startswith("v1:"), "file identity is not canonical")
    locked_error = load(root / "scenario-delete-file-locked.json")
    checks.require("already in use" in locked_error["error"],
                   "separate-process descriptor lock did not block deletion")
    attached = load(root / "scenario-after-restart.json")
    volume_id = (root / "scenario-volume-id.txt").read_text().strip()
    volume = next(item for item in attached["disks"] if item["id"] == volume_id)
    checks.require(volume["state"] == "ready" and len(volume["attachments"]) == 1,
                   "attachment did not survive manager restart")
    attached_error = load(root / "scenario-delete-attached.json")
    checks.require("attached" in attached_error["error"], "attached delete was not rejected")

    final = load(root / "scenario-final.json")
    writable_id = (root / "scenario-writable-id.txt").read_text().strip()
    final_volume = next(item for item in final["disks"] if item["id"] == volume_id)
    final_writable = next(item for item in final["disks"] if item["id"] == writable_id)
    checks.require(final_volume["state"] == "ready", "writable cleanup removed named volume")
    checks.require(final_writable["state"] == "deleted", "writable disk was not cleaned")
    checks.require((root / "scenario-volume-before.sha256").read_text().split()[0]
                   == (root / "scenario-volume-after.sha256").read_text().split()[0],
                   "persistent volume bytes changed across managers")
    volume_file = work / f"scenario/storage/volumes/{volume_id}/data.ext4"
    mode = stat.S_IMODE(volume_file.stat().st_mode)
    checks.require(mode == 0o600 and not volume_file.is_symlink(), "unsafe volume file")
    checks.require(volume_file.stat().st_size == 128 * 1024 * 1024,
                   "wrong logical volume capacity")
    checks.require(volume_file.stat().st_blocks * 512 < volume_file.stat().st_size // 4,
                   "volume is not sparse")
    checks.require(integrity(work / "scenario/state/state.sqlite3", checks) == 0,
                   "scenario retained live operation leases")

    enospc = load(root / "enospc-failure.json")
    recovered = load(root / "enospc-recovered.json")
    checks.require("host filesystem has no space" in enospc["error"],
                   "real APFS ENOSPC was not typed")
    checks.require(disk(recovered, "ready") is not None, "ENOSPC retry did not recover")
    checks.require((root / "enospc-sentinel-before.sha256").read_text()
                   == (root / "enospc-sentinel-after.sha256").read_text(),
                   "pressure changed unrelated sentinel")

    templates = list((work / "scenario/storage/templates").glob("*.ext4"))
    checks.require(len(templates) == 1, "template key count changed")
    checks.require("containerization-0.47.0_koala-c05.1-ext4-journal-v2" in templates[0].name,
                   "template key omits builder or format version")
    checks.require(stat.S_IMODE(templates[0].stat().st_mode) == 0o400,
                   "template is writable")
    template_uuid = templates[0].read_bytes()[1128:1144]
    volume_uuid = volume_file.read_bytes()[1128:1144]
    checks.require(template_uuid != volume_uuid and any(volume_uuid),
                   "published volume retained the template filesystem UUID")

    print(f"C05 validation passed: {checks.count} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
