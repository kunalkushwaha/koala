#!/usr/bin/env python3
"""Independent validator for C04 extraction, publication and pruning evidence."""

from __future__ import annotations

import hashlib
import json
import plistlib
import sqlite3
import stat
import sys
import tarfile
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, condition, message):
        self.count += 1
        if not condition: raise AssertionError(message)


def load(path): return json.loads(path.read_text())
def status(root, name): return int((root / f"{name}.status").read_text())


def normalized_members(archive):
    return {member.name.lstrip("./"): member for member in archive.getmembers()}


def main():
    if len(sys.argv) != 2: return 2
    root = Path(sys.argv[1]).resolve(); checks = Checks()
    metadata = load(root / "registry-metadata.json")["prepared"]
    one = load(root / "prepared-operation-one.json")
    two = load(root / "prepared-operation-two.json")
    checks.require(one["state"] == two["state"] == "succeeded", "prepared pulls failed")
    checks.require(one["result"] == two["result"], "concurrent preparation differed")
    result = one["result"]; prepared = result["prepared"]
    checks.require(result["manifestDigest"] == metadata["manifestDigest"], "manifest identity")
    checks.require(result["configDigest"] == metadata["configDigest"], "config identity")
    checks.require(result["layerDigests"] == metadata["layerDigests"], "layer identities")
    checks.require(prepared["builderVersion"] == "containerization-0.47.0+koala-c04.1"
                   and prepared["formatVersion"] == "ext4-v1", "prepared versions")
    canonical = (f'{{"builderVersion":"{prepared["builderVersion"]}",'
                 f'"formatVersion":"{prepared["formatVersion"]}",'
                 f'"manifestDigest":"{result["manifestDigest"]}",'
                 f'"platform":"{result["platform"]}"}}').encode()
    checks.require(prepared["cacheKey"] == "sha256:" + hashlib.sha256(canonical).hexdigest(),
                   "prepared cache key")
    key_record = load(root / "prepared-key-record.json")
    checks.require(key_record["artifactDigest"] == prepared["artifactDigest"]
                   and key_record["cacheKey"] == prepared["cacheKey"], "durable key record")
    observed_stat = load(root / "prepared-stat.json")
    allocated = observed_stat["allocatedBlocks"] * 512
    checks.require(observed_stat["logicalBytes"] == prepared["logicalBytes"], "logical size")
    checks.require(allocated == prepared["allocatedBytes"] and allocated > 0,
                   "allocated byte accounting")
    checks.require(observed_stat["mode"] == "-r--------" and observed_stat["links"] == 1,
                   "prepared artifact mode/publication")

    with tarfile.open(root / "prepared-rootfs.tar", "r:") as archive:
        members = normalized_members(archive)
        checks.require("app/remove.txt" not in members, "regular whiteout failed")
        checks.require("app/opaque/old.txt" not in members, "opaque whiteout failed")
        checks.require(archive.extractfile(members["app/keep.txt"]).read() == b"new\n",
                       "layer replacement failed")
        checks.require(archive.extractfile(members["app/opaque/new.txt"]).read() == b"new-opaque\n",
                       "opaque replacement missing")
        passwd = archive.extractfile(members["etc/passwd"]).read()
        checks.require(b"agent:x:1001:1001:" in passwd, "named user data missing")
        owned = members["home/agent/data"]
        checks.require((owned.uid, owned.gid, owned.mode) == (1001, 1001, 0o640),
                       "numeric ownership or mode changed")
        keep = members["app/keep.txt"]; keep_hard = members["app/keep-hard"]
        checks.require(all((item.uid, item.gid, item.mode) == (1001, 1001, 0o640)
                           for item in (keep, keep_hard)),
                       "replacement metadata changed")
        checks.require(any(item.pax_headers.get("SCHILY.xattr.user.koala") == "present"
                           for item in (keep, keep_hard)),
                       "supported xattr changed")
        checks.require(sum(item.islnk() for item in (keep, keep_hard)) == 1
                       and (keep.linkname.lstrip("/") == "app/keep-hard"
                            or keep_hard.linkname.lstrip("/") == "app/keep.txt"),
                       "hardlink changed")
        checks.require(members["app/relative-link"].issym()
                       and members["app/relative-link"].linkname == "keep.txt", "relative symlink")
        checks.require(members["app/absolute-link"].issym()
                       and members["app/absolute-link"].linkname == "/etc/passwd", "absolute symlink")

    for kind in ("traversal", "hardlink", "duplicate", "special", "diffid",
                 "whiteout", "trailing", "zstd"):
        operation = load(root / f"{kind}-operation.json")
        checks.require(operation["state"] == "failed"
                       and operation["errorCode"] == "IMAGE_INCOMPATIBLE",
                       f"hostile {kind} image was not rejected")
    bomb = load(root / "bomb-operation.json")
    checks.require(bomb["state"] == "failed"
                   and bomb["errorCode"] == "RESOURCE_EXHAUSTED",
                   "compressed expansion bomb was not bounded")
    checks.require(not (root / "host-escape").exists(), "traversal wrote outside image")
    checks.require(status(root, "offline-before-prune") == 200, "offline prepared reuse failed")

    protected = load(root / "prune-protected-operation.json")
    rollback = load(root / "prune-rollback-operation.json")
    unreferenced = load(root / "prune-unreferenced-operation.json")
    checks.require(protected["result"] == {"allocatedBytesReclaimed": 0, "artifactsRemoved": 0},
                   "operation reference did not protect artifact")
    checks.require(rollback["result"] == {"allocatedBytesReclaimed": 0, "artifactsRemoved": 0},
                   "rollback reference did not protect artifact")
    checks.require(unreferenced["result"]["artifactsRemoved"] == 1
                   and unreferenced["result"]["allocatedBytesReclaimed"] == allocated,
                   "unreferenced prune accounting")
    checks.require(status(root, "offline-after-prune") == 404, "pruned image remained ready")

    audit = [json.loads(line) for line in (root / "registry-audit.jsonl").read_text().splitlines()]
    for digest in metadata["layerDigests"]:
        path = "/content/" + digest
        checks.require(sum(item["path"] == path and item["method"] == "GET" for item in audit) == 1,
                       "concurrent preparation duplicated layer download")

    entitlements = plistlib.loads((root / "signing/entitlements.plist").read_bytes())
    checks.require(entitlements == {"com.apple.security.app-sandbox": True},
                   "extractor authority exceeds App Sandbox")
    checks.require("valid on disk" in (root / "signing/verify.stderr").read_text(),
                   "extractor signature verification missing")

    database = root / "work/state/state.sqlite3"
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        checks.require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                       "state database integrity")
        prepared_rows = connection.execute(
            "SELECT count(*) FROM artifacts WHERE kind='prepared-ext4'").fetchone()[0]
        refs = connection.execute("SELECT count(*) FROM artifact_refs").fetchone()[0]
    finally: connection.close()
    checks.require(prepared_rows == 0 and refs == 0, "prune left state references")
    checks.require(not any((root / "work/images/prepared/keys").glob("*.json")),
                   "prune left prepared key")
    checks.require(not any((root / "work/images/prepared/blobs/sha256").iterdir()),
                   "prune left prepared blob")
    staging = root / "work/images/prepared/.staging"
    checks.require(not any(path.is_file() for path in staging.rglob("*")),
                   "preparation left staging files")
    checks.require(not any((root / "work/images/prepared/.trash").iterdir()),
                   "prune left trash files")

    report = {"status": "ok", "schemaVersion": 1, "checks": checks.count,
              "artifactDigest": prepared["artifactDigest"], "allocatedBytes": allocated}
    (root / "validation.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(json.dumps(report, sort_keys=True)); return 0


if __name__ == "__main__":
    try: raise SystemExit(main())
    except (AssertionError, KeyError, ValueError, sqlite3.DatabaseError, tarfile.TarError) as error:
        print(f"C04 validation failed: {error}", file=sys.stderr); raise SystemExit(1)
