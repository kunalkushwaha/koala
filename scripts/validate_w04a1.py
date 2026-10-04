#!/usr/bin/env python3
import json
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from koala_schema import current_schema_version  # noqa: E402


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W04A1 validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    case = evidence / "case"
    paths = json.loads((case / "paths.json").read_text())
    outcomes = {o["name"]: o for o in json.loads((case / "outcomes.json").read_text())}
    db = sqlite3.connect(f"file:{evidence / 'state.sqlite3'}?mode=ro&immutable=1", uri=True)
    db.row_factory = sqlite3.Row
    checks = Checks()
    checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok", "integrity")
    checks.require(db.execute("pragma foreign_key_check").fetchall() == [], "foreign keys")
    checks.require(db.execute("pragma user_version").fetchone()[0] == current_schema_version(),
                   "current schema")
    columns = [r["name"] for r in db.execute("pragma table_info(file_transfers)")]
    checks.require({"vm_id", "run_id", "operation_id", "acknowledged_bytes", "acknowledged_entries",
                    "manifest_digest", "retain_until"} <= set(columns), "ledger columns")

    def row(name):
        return db.execute("select * from file_transfers where id=?",
                          (outcomes[name]["transferID"],)).fetchone()

    manifest = paths["manifest"][0]
    done = row("completed")
    checks.require(done["state"] == "completed" and done["manifest_digest"] == manifest
                   and done["acknowledged_bytes"] == 150000 and done["acknowledged_entries"] == 2,
                   "completed only with the receiver-acknowledged manifest and full progress")
    checks.require(outcomes["completed"]["note"] == "resumed at 65536",
                   "resume continued at the exact acknowledged in-entry offset")
    bad = row("offset-violation")
    checks.require(bad["state"] == "failed" and bad["error_code"] == "TRANSFER_OFFSET"
                   and bad["manifest_digest"] is None and bad["acknowledged_bytes"] <= 65536,
                   "offset violation failed without completion or overclaiming")
    cancelled = row("cancelled")
    checks.require(cancelled["state"] == "cancelled" and cancelled["manifest_digest"] is None,
                   "cancel durable without completion")
    from_guest = row("from-guest")
    checks.require(from_guest["state"] == "completed" and from_guest["direction"] == "from-guest"
                   and from_guest["manifest_digest"] == outcomes["from-guest"]["note"] == manifest,
                   "from-guest completed on the exact manifest")
    checks.require(outcomes["stale-run-refused"]["note"] == "STALE_RUN"
                   and db.execute("select count(*) from file_transfers").fetchone()[0] == 4,
                   "stale run created no record")
    for transfer in db.execute("select * from file_transfers"):
        terminal = transfer["state"] in ("completed", "cancelled", "failed")
        checks.require(terminal == (transfer["finished_at"] is not None)
                       and (transfer["retain_until"] is not None) == terminal,
                       "terminal rows carry finish and retention times")
        operation = db.execute("select state,run_id,vm_id from operations where id=?",
                               (transfer["operation_id"],)).fetchone()
        expected = {"completed": "succeeded", "cancelled": "cancelled", "failed": "failed"}
        checks.require(operation["state"] == expected[transfer["state"]]
                       and operation["run_id"] == transfer["run_id"]
                       and operation["vm_id"] == transfer["vm_id"], "operation mirrors transfer")
    keys = db.execute("select key,expires_at from idempotency_keys "
                      "where scope like 'file-transfer:%'").fetchall()
    checks.require(sorted(k["key"] for k in keys) == ["k1", "k2"]
                   and all(k["expires_at"] for k in keys),
                   "one key per keyed request, expiring after terminal state")
    print(f"W04A1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
