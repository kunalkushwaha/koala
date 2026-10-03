#!/usr/bin/env python3
import json
import sqlite3
import sys
from pathlib import Path


def main() -> None:
    if len(sys.argv) != 6:
        raise SystemExit(
            "usage: snapshot_c10b_transaction.py ROOT STAGE PHASE EXIT OUTPUT")
    root = Path(sys.argv[1])
    stage, phase, exit_status = sys.argv[2], sys.argv[3], int(sys.argv[4])
    output = Path(sys.argv[5])
    connection = sqlite3.connect(root / "state/state.sqlite3")
    connection.row_factory = sqlite3.Row
    try:
        operation = connection.execute(
            "select state,checkpoint from operations where id='update-transaction'"
        ).fetchone()
        generation = connection.execute(
            "select current_spec_generation from vms where id='vm-transaction'"
        ).fetchone()[0]
        spec_count = connection.execute(
            "select count(*) from vm_specs where vm_id='vm-transaction'"
        ).fetchone()[0]
        operation_pins = connection.execute(
            "select count(*) from artifact_refs where owner_kind='operation' "
            "and owner_id='update-transaction'"
        ).fetchone()[0]
        integrity = connection.execute("pragma integrity_check").fetchone()[0]
        foreign_keys = len(connection.execute("pragma foreign_key_check").fetchall())
    finally:
        connection.close()
    report = {
        "stage": stage,
        "phase": phase,
        "exitStatus": exit_status,
        "operationState": operation["state"] if operation else None,
        "operationCheckpoint": operation["checkpoint"] if operation else None,
        "generation": generation,
        "specCount": spec_count,
        "operationPins": operation_pins,
        "integrity": integrity,
        "foreignKeyViolations": foreign_keys,
    }
    expected = {
        ("accept", "before"): (None, 1, 1, 0),
        ("accept", "after"): ("pending", 1, 1, 1),
        ("commit", "before"): ("pending", 1, 1, 1),
        ("commit", "after"): ("succeeded", 2, 2, 0),
    }.get((stage, phase))
    if expected is None:
        raise SystemExit("invalid stage/phase")
    actual = (
        report["operationState"], generation, spec_count, operation_pins)
    if exit_status != 86 or actual != expected or integrity != "ok" or foreign_keys:
        raise SystemExit(
            f"transaction crash evidence mismatch: expected={expected}, actual={actual}, "
            f"exit={exit_status}, integrity={integrity}, foreignKeys={foreign_keys}")
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
