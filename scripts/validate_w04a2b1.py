#!/usr/bin/env python3
"""Independent checks over W04A2B1 evidence: fixture reports and transfer ledgers."""
import json
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from koala_schema import current_schema_version  # noqa: E402

HOST = {
    # case: (state, error) of the to-guest transfer
    "host-relay-round-trip": ("completed", None),
    "host-kill-after-record": ("completed", None),
    # Published without a commit record: `recover` proves the publication.
    "host-kill-after-publish": ("completed", None),
    "host-kill-entry-created": ("failed", "TRANSFER_AGENT_LOST"),
}
LEAN = ["lean-round-trip", "lean-resume", "lean-agent-substitution", "lean-agent-traversal",
        "lean-cancel-preserves", "lean-agent-death", "lean-from-guest-fifo",
        "lean-from-guest-devices", "lean-worker-stopped"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W04A2B1 validation failed: {message}")


def ledger(path):
    db = sqlite3.connect(f"file:{path}?mode=ro&immutable=1", uri=True)
    db.row_factory = sqlite3.Row
    return db


def check_ledger(checks, db, label):
    checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok", f"{label} integrity")
    checks.require(db.execute("pragma foreign_key_check").fetchall() == [], f"{label} foreign keys")
    checks.require(db.execute("pragma user_version").fetchone()[0] == current_schema_version(),
                   f"{label} schema")
    for row in db.execute("select * from file_transfers"):
        terminal = row["state"] in ("completed", "failed", "cancelled")
        checks.require((row["manifest_digest"] is not None) == (row["state"] == "completed"),
                       f"{label}: digest only on completion")
        if terminal:
            checks.require(row["finished_at"] is not None and row["retain_until"] is not None,
                           f"{label}: terminal times")


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    host = json.loads((evidence / "host" / "host-report.json").read_text())
    by_name = {c["name"]: c for c in host["cases"]}
    checks.require(set(by_name) == set(HOST) and all(c["passed"] for c in host["cases"]),
                   "host cases all present and passed")
    for name, (state, error) in HOST.items():
        db = ledger(evidence / "host" / name / "state" / "state.sqlite3.copy")
        check_ledger(checks, db, name)
        row = db.execute("select state,error_code,manifest_digest from file_transfers "
                         "where direction='to-guest'").fetchone()
        checks.require(row["state"] == state and row["error_code"] == error,
                       f"{name}: ledger {dict(row)}")
    lean = json.loads((evidence / "guest" / "lean-report.json").read_text())
    lean_cases = {c["name"]: c for c in lean["cases"]}
    checks.require(list(lean_cases) == LEAN and all(c["passed"] for c in lean["cases"]),
                   "lean cases all present and passed")
    db = ledger(evidence / "guest" / "lean" / "state" / "state.sqlite3.copy")
    check_ledger(checks, db, "lean")
    rows = db.execute("select direction,state,error_code,guest_path from file_transfers "
                      "order by created_at, rowid").fetchall()
    states = [(r["direction"], r["guest_path"], r["state"], r["error_code"]) for r in rows]
    for expected in [("to-guest", "/work/in", "completed", None),
                     ("from-guest", "/work/in", "completed", None),
                     ("to-guest", "/work/resume", "completed", None),
                     ("to-guest", "/work/pre", "cancelled", "TRANSFER_CANCELLED"),
                     ("to-guest", "/work/pre", "failed", "TRANSFER_AGENT_LOST"),
                     ("from-guest", "/work/fifo-src", "failed", "TRANSFER_INVALID_ENTRY"),
                     ("from-guest", "/dev", "failed", "TRANSFER_INVALID_ENTRY")]:
        checks.require(expected in states, f"lean ledger has {expected}")
    digests = {r["manifest_digest"] for r in db.execute(
        "select manifest_digest from file_transfers where guest_path='/work/in'")}
    checks.require(len(digests) == 1 and None not in digests,
                   "the round trip's two directions agree on one manifest")
    helpers = (evidence / "guest-helper-file.txt").read_text()
    checks.require(helpers.count("statically linked") == 2 and "aarch64" in helpers,
                   "guest helpers are static Linux arm64")
    print(f"W04A2B1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
