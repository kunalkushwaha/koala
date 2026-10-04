#!/usr/bin/env python3
"""Independent checks over W08A1 evidence. Segment files are parsed and
checksummed here, without the Swift codec, and reconciled with SQLite."""
import hashlib
import json
import os
import sqlite3
import stat
import struct
import sys
from pathlib import Path

POLY = 0x82F63B78
TABLE = []
for i in range(256):
    value = i
    for _ in range(8):
        value = (value >> 1) ^ POLY if value & 1 else value >> 1
    TABLE.append(value)


def crc32c(data, seed=0):
    crc = seed ^ 0xFFFFFFFF
    for byte in data:
        crc = TABLE[(crc ^ byte) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF


assert crc32c(b"123456789") == 0xE3069283
FAULT_POINTS = ["afterSegmentReserve", "afterRotationReserve", "afterSegmentCreate",
                "afterRecordWrite", "afterFsync", "afterCommit", "afterEvictionCommit",
                "afterUnlink"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W08A1 validation failed: {message}")


def expected_payload(counter, size=30_000):
    data = bytearray(f"W08A1:{counter:08d}:".encode())
    state = (counter * 2_654_435_761 + 1) & 0xFFFFFFFF
    while len(data) < size:
        state = (state * 1_103_515_245 + 12_345) & 0xFFFFFFFF
        data.append((state >> 16) & 0xFF)
    return bytes(data)


def parse(path, committed):
    data = path.read_bytes()
    records, offset = [], 0
    while offset < len(data):
        version, channel, sequence, length, stored = struct.unpack(">BBQII", data[offset:offset + 18])
        payload = data[offset + 18:offset + 18 + length]
        assert version == 1 and 0 < length <= 65_536 and len(payload) == length, path
        assert crc32c(payload, crc32c(data[offset:offset + 14])) == stored, f"crc {path}@{offset}"
        records.append((sequence, channel, payload))
        offset += 18 + length
    assert offset == committed == len(data), f"{path}: {offset} {committed} {len(data)}"
    return records


def inventory(checks, root, label, payloads=True):
    """Reconciles one spool: rows, files, records and gap coverage."""
    db = sqlite3.connect(f"file:{root / 'state' / 'state.sqlite3'}?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    streams = db.execute("SELECT * FROM log_streams").fetchall()
    segments = db.execute("SELECT * FROM log_segments").fetchall()
    logs = root / "logs"
    files = {name for name in os.listdir(logs) if name.endswith(".seg")}
    checks.require(files == {row["file_name"] for row in segments}, f"{label}: files match segment rows")
    checks.require(db.execute("SELECT count(*) FROM log_file_cleanup").fetchone()[0] == 0,
                   f"{label}: no unlink intent left")
    checks.require(stat.S_IMODE(os.lstat(logs).st_mode) == 0o700, f"{label}: logs directory is 0700")
    result = {}
    for stream in streams:
        sid = stream["id"]
        covered = {}
        retained = 0
        for segment in [row for row in segments if row["stream_id"] == sid]:
            path = logs / segment["file_name"]
            info = os.lstat(path)
            checks.require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600,
                           f"{label}: {path.name} is a private regular file")
            records = parse(path, segment["committed_bytes"])
            retained += segment["committed_bytes"]
            previous = segment["first_sequence"] - 1
            for sequence, _, payload in records:
                checks.require(previous < sequence < segment["next_sequence"],
                               f"{label}: sequence {sequence} inside its segment range")
                previous = sequence
                checks.require(sequence not in covered, f"{label}: sequence {sequence} once")
                covered[sequence] = ("record", hashlib.sha256(payload).hexdigest())
                if payloads:
                    counter = int(payload[6:14])
                    checks.require(payload == expected_payload(counter),
                                   f"{label}: record {sequence} is byte-exact (counter {counter})")
        for gap in db.execute("SELECT * FROM log_gaps WHERE stream_id=?", (sid,)):
            for sequence in range(gap["first_sequence"], gap["last_sequence"] + 1):
                checks.require(sequence not in covered, f"{label}: gap/record overlap at {sequence}")
                covered[sequence] = ("gap", gap["reason"])
        checks.require(set(covered) == set(range(1, stream["next_sequence"])),
                       f"{label}: every sequence of {sid} is a record or an explicit gap")
        checks.require(retained == stream["retained_bytes"], f"{label}: retained bytes reconcile")
        result[sid] = covered
    return result


def summary_map(summary):
    mapped = {}
    for stream in summary:
        entries = {}
        for entry in stream["entries"]:
            if "record" in entry:
                entries[entry["record"]] = ("record", entry["sha256"])
            else:
                for sequence in range(entry["gap"][0], entry["gap"][1] + 1):
                    entries[sequence] = ("gap", entry["reason"])
        mapped[stream["id"]] = entries
    return mapped


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()

    for point in FAULT_POINTS:
        root = evidence / "crash" / point
        checks.require(int((root / "crash.exit").read_text()) == 86, f"{point}: crashed at the point")
        report = json.loads((root / "recover.json").read_text())
        independent = inventory(checks, root, point)
        # The spool's own view after recovery+append equals the independent parse.
        checks.require(summary_map(report["afterAppend"]) == independent,
                       f"{point}: spool reads match the independent inventory")
        # Nothing committed was lost: every recovered record survives the
        # post-recovery append or is inside an explicit eviction gap.
        after = summary_map(report["afterAppend"])
        for sid, entries in summary_map(report["recovered"]).items():
            for sequence, value in entries.items():
                checks.require(after[sid].get(sequence) in (value, ("gap", "evicted")),
                               f"{point}: sequence {sequence} kept or explicitly evicted")
        # The six prepared records were committed before the crash.
        prepared = [stream for stream in report["recovered"] if any("record" in e for e in stream["entries"])]
        hashes = {e["sha256"] for stream in report["recovered"] for e in stream["entries"] if "record" in e}
        evicted = any(e.get("reason") == "evicted" for stream in report["recovered"] for e in stream["entries"])
        for counter in range(6):
            present = hashlib.sha256(expected_payload(counter)).hexdigest() in hashes
            checks.require(present or evicted, f"{point}: prepared record {counter} survived")
        checks.require(prepared, f"{point}: recovered data present")
        r = report["report"]
        if point in ("afterRecordWrite", "afterFsync"):
            checks.require(r["uncommittedTailsTruncated"] == 1, f"{point}: uncommitted tail truncated")
        if point in ("afterEvictionCommit", "afterUnlink"):
            checks.require(r["cleanupIntentsCompleted"] == 1, f"{point}: unlink intent finished")
        checks.require(r["corruptSegments"] == 0 and r["missingSegments"] == 0,
                       f"{point}: no committed damage invented")

    flood = json.loads((evidence / "flood.json").read_text())
    checks.require(flood["maxTotalBytes"] <= flood["totalBound"], "flood: total bound held")
    checks.require(flood["maxRunBytes"] <= flood["perRunBound"], "flood: per-run bound held")
    checks.require(flood["ingressHighWater"] <= flood["ingressCapacity"], "flood: ingress bound held")
    checks.require(flood["offerMicros"]["p99"] < 1_000 and flood["offerMicros"]["max"] < 20_000,
                   f"flood: offers stayed non-blocking {flood['offerMicros']}")
    checks.require(flood["controlMicros"]["samples"] > 100 and flood["controlMicros"]["p99"] < 50_000,
                   f"flood: control path kept answering {flood['controlMicros']}")
    checks.require(flood["fdsAfter"] == flood["fdsBefore"], "flood: no descriptor leak")
    checks.require(flood["canaryAuditRefusals"] == 3, "flood: canary audit inputs refused")
    reasons = {e.get("reason") for s in flood["streams"] for e in s["entries"] if "gap" in e}
    checks.require({"dropped", "quota", "evicted"} <= reasons, f"flood: drop, quota and eviction gaps {reasons}")
    inventory(checks, evidence / "flood", "flood", payloads=False)
    canary = (evidence / "host-canary.txt").read_text().strip().encode()
    for path in (evidence / "flood").rglob("*"):
        if path.is_file():
            data = path.read_bytes()
            checks.require(canary not in data, f"flood: host canary absent from {path.name}")
            if path.name.startswith("state.sqlite3"):
                checks.require(b"GUEST-CANARY" not in data, f"flood: no guest bytes in {path.name}")
    print(f"W08A1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
