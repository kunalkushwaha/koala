#!/usr/bin/env python3
"""Independent checks over W08A2 evidence: producers and the audit projector
recover from a crash at every spool commit point without duplicating or
losing a byte, and project each operation exactly once."""
import hashlib
import json
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import validate_w08a1  # noqa: E402  (independent segment parser and inventory)

POINTS = ["afterSegmentReserve", "afterRotationReserve", "afterSegmentCreate",
          "afterRecordWrite", "afterFsync", "afterCommit"]


def main():
    evidence = Path(sys.argv[1])
    checks = validate_w08a1.Checks()
    for point in POINTS:
        root = evidence / "producer" / point
        checks.require(int((root / "crash.exit").read_text()) == 86, f"{point}: crashed at the point")
        out = json.loads((root / "out.json").read_text())
        serial = (root / "serial.log").read_bytes()
        checks.require(out["serialSHA256"] == hashlib.sha256(serial).hexdigest()
                       and out["serialBytes"] == len(serial) == 600_000,
                       f"{point}: the serial stream equals the file exactly")
        checks.require(out["gaps"] == [], f"{point}: no gap invented")
        # Independently: the segment bytes, in sequence order, are the file.
        coverage = validate_w08a1.inventory(checks, root, point, payloads=False)
        db = sqlite3.connect(f"file:{root / 'state' / 'state.sqlite3'}?mode=ro", uri=True)
        db.row_factory = sqlite3.Row
        joined = b""
        for segment in db.execute("SELECT * FROM log_segments ORDER BY stream_id, segment_index"):
            for _, _, payload in validate_w08a1.parse(root / "logs" / segment["file_name"],
                                                       segment["committed_bytes"]):
                joined += payload
        checks.require(joined == serial, f"{point}: segment payloads reassemble the file")
        cursor = db.execute("SELECT source_cursor FROM log_streams").fetchone()[0]
        checks.require(cursor == len(serial), f"{point}: the source cursor is the file length")
        failed = [row[0] for row in db.execute(
            "SELECT id FROM operations WHERE state='failed' ORDER BY id")]
        audited = sorted(out["auditOperationIDs"])
        checks.require(audited == failed and len(set(audited)) == len(audited) == 7,
                       f"{point}: each failed operation audited exactly once")
        rows = db.execute("SELECT count(*) FROM audit_events WHERE kind='operation.failed'").fetchone()[0]
        checks.require(rows == 7, f"{point}: seven operation.failed rows")
        checks.require(len(coverage) == 1, f"{point}: one serial stream")
    print(f"W08A2 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
