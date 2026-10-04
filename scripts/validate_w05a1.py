#!/usr/bin/env python3
import json
import os
import sqlite3
import sys
from pathlib import Path

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W05A1 validation failed: {message}")


EXPECTED_AUTHORIZATION = {
    "canonical-rw": "authorized",
    "final-symlink": "GRANT_REQUIRED: source is not canonical",
    "symlinked-component": "GRANT_REQUIRED: source is not canonical",
    "case-variant": "GRANT_REQUIRED: source is not canonical",
    "group-writable-rw": "GRANT_REQUIRED: writable source must be user-owned and not group/other writable",
    "file": "GRANT_REQUIRED: source is not a directory",
    "koala-root": "GRANT_REQUIRED: source overlaps Koala state",
    "inside-koala-root": "GRANT_REQUIRED: source overlaps Koala state",
    "contains-koala-root": "GRANT_REQUIRED: source overlaps Koala state",
    "foreign-owner-ro": "authorized",
    "foreign-owner-rw": "GRANT_REQUIRED: writable source must be user-owned and not group/other writable",
}

EXPECTED_BOOTS = [
    ("broadened", "GRANT_REQUIRED", 0, False),
    ("restored", "launched:Failed", 1, True),
    ("replaced", "GRANT_REQUIRED", 0, False),
    ("symlink", "GRANT_REQUIRED", 0, False),
]


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: validate_w05a1.py EVIDENCE")
    evidence = Path(sys.argv[1]).resolve()
    report = json.loads((evidence / "report.json").read_text())
    checks = Checks()
    checks.require(report["schemaVersion"] == 1, "report schema")

    outcomes = {case["name"]: case["outcome"] for case in report["authorization"]}
    checks.require(outcomes == EXPECTED_AUTHORIZATION, f"authorization matrix {outcomes}")
    boots = [(b["name"], b["outcome"], b["launches"], b["runExists"]) for b in report["boots"]]
    checks.require(boots == EXPECTED_BOOTS, f"boot revalidation matrix {boots}")

    koala = Path(report["koalaRoot"])
    hosts = koala.parent / "host"
    connection = sqlite3.connect(f"file:{evidence / 'state.sqlite3'}?mode=ro&immutable=1", uri=True)
    connection.row_factory = sqlite3.Row
    checks.require(connection.execute("pragma integrity_check").fetchone()[0] == "ok", "integrity")
    checks.require(connection.execute("pragma foreign_key_check").fetchall() == [], "foreign keys")
    checks.require(connection.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA, "current schema")
    columns = [row["name"] for row in connection.execute("pragma table_info(share_grants)")]
    checks.require(columns == ["vm_id", "generation", "destination", "source_path", "read_only",
                               "device", "inode", "owner_uid", "mode", "authorized_at"],
                   "share_grants columns")
    keys = sorted((row["name"], row["pk"]) for row in connection.execute(
        "pragma table_info(share_grants)") if row["pk"])
    checks.require(keys == [("destination", 3), ("generation", 2), ("vm_id", 1)],
                   "share_grants primary key")
    foreign = [(row["table"], row["from"], row["to"]) for row in connection.execute(
        "pragma foreign_key_list(share_grants)")]
    checks.require(sorted(foreign) == [("vm_specs", "generation", "generation"),
                                       ("vm_specs", "vm_id", "vm_id")], "generation foreign key")

    def rows(generation):
        return [dict(row) for row in connection.execute(
            "select * from share_grants where vm_id='share-vm' and generation=? "
            "order by destination", (generation,))]

    for generation, key in ((1, "generationOne"), (2, "generationTwo")):
        stored = rows(generation)
        expected = report[key]
        checks.require(len(stored) == len(expected) == 2, f"generation {generation} grant count")
        for row, record in zip(stored, expected):
            checks.require(
                (row["source_path"], row["destination"], bool(row["read_only"]),
                 row["device"], row["inode"], row["owner_uid"], row["mode"])
                == (record["sourcePath"], record["destination"], record["readOnly"],
                    record["device"], record["inode"], record["ownerUID"], record["mode"]),
                f"generation {generation} row {row['destination']}")
        spec = json.loads(connection.execute(
            "select normalized_json from vm_specs where vm_id='share-vm' and generation=?",
            (generation,)).fetchone()[0])
        checks.require(
            sorted((s["source"], s["destination"], s["readOnly"]) for s in spec["shares"])
            == sorted((r["source_path"], r["destination"], bool(r["read_only"])) for r in stored),
            f"generation {generation} grants equal spec shares")

    # Recorded identities are the real host directories, compared with os.stat.
    def identity(path):
        status = os.stat(path, follow_symlinks=False)
        return status.st_dev & 0xFFFFFFFF, status.st_ino

    by_destination = {row["destination"]: row for row in rows(1)}
    checks.require((by_destination["/src"]["device"], by_destination["/src"]["inode"])
                   == identity(hosts / "source"), "generation 1 /src host identity")
    checks.require((by_destination["/out"]["device"], by_destination["/out"]["inode"])
                   == identity(hosts / "output"), "generation 1 /out host identity")
    second = {row["destination"]: row for row in rows(2)}
    checks.require((second["/out"]["device"], second["/out"]["inode"])
                   == identity(hosts / "away"),
                   "generation 2 /out identity is the moved-away original")
    checks.require(os.path.islink(hosts / "output-two"), "replacement path is now a symlink")
    checks.require(by_destination["/out"]["mode"] & 0o777 == 0o700
                   and by_destination["/src"]["read_only"] == 1, "recorded access and mode")

    runs = [dict(row) for row in connection.execute("select id from runs order by id")]
    checks.require(runs == [{"id": "run-1-restored"}], "only the restored boot created a run")
    leases = connection.execute("select count(*) from leases").fetchone()[0]
    checks.require(leases == 0, "no leases for refused boots")

    views = report["views"]
    checks.require([(v["destination"], v["access"], v["diskAccounting"], v["hostTrust"])
                    for v in views]
                   == [("/out", "RW", "excluded", "untrusted-output"),
                       ("/src", "RO", "excluded", "read-only")], "inspection views")
    print(f"W05A1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
