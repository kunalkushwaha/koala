#!/usr/bin/env python3
"""Independent checks over W04A2B2 evidence."""
import json
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from koala_schema import current_schema_version  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
JOB = ["job-control-helper", "job-startup-recovery", "job-api-to-guest-resume",
       "job-api-attach-refusals", "job-api-from-guest", "job-api-backpressure",
       "job-api-terminal-refused", "job-worker-stopped"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W04A2B2 validation failed: {message}")


def report(path):
    data = json.loads(path.read_text())
    return {c["name"]: c for c in data["cases"]}


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    job = report(evidence / "job" / "job-report.json")
    checks.require(list(job) == JOB and all(c["passed"] for c in job.values()), "job cases")
    checks.require(job["job-api-attach-refusals"]["detail"]
                   == "409 STALE_RUN, 404 NOT_FOUND, 400 INVALID_ARGUMENT, 409 TRANSFER_ATTACHED",
                   "refusals before upgrade carry the contract codes")
    for mode in ("host", "lean"):
        cases = report(evidence / ("host" if mode == "host" else "guest") / f"{mode}-report.json")
        checks.require(cases and all(c["passed"] for c in cases.values()), f"{mode} regression")
    db = sqlite3.connect(f"file:{evidence / 'job-state.sqlite3'}?mode=ro&immutable=1", uri=True)
    db.row_factory = sqlite3.Row
    checks.require(db.execute("pragma integrity_check").fetchone()[0] == "ok", "integrity")
    checks.require(db.execute("pragma user_version").fetchone()[0] == current_schema_version(),
                   "schema")
    rows = {(r["direction"], r["guest_path"]): r for r in db.execute("select * from file_transfers")}
    checks.require(rows[("to-guest", "/work/lost")]["error_code"] == "TRANSFER_INTERRUPTED",
                   "startup recovery recorded")
    for key in [("to-guest", "/work/api-in"), ("from-guest", "/work/api-in"),
                ("to-guest", "/work/api-large")]:
        checks.require(rows[key]["state"] == "completed" and rows[key]["manifest_digest"],
                       f"{key} completed with a manifest")
    checks.require(rows[("to-guest", "/work/api-in")]["manifest_digest"]
                   == rows[("from-guest", "/work/api-in")]["manifest_digest"],
                   "both directions agree on the manifest")
    checks.require(rows[("to-guest", "/work/api-large")]["acknowledged_bytes"] == 12 << 20,
                   "large burst fully acknowledged")
    contract = json.loads((ROOT / "docs/contracts/openapi.json").read_text())
    stream = contract["paths"]["/v1/file-transfers/{id}/stream"]["get"]
    checks.require(set(stream["responses"]) == {"101", "400", "404", "409", "410", "429"}
                   and stream["x-koala-stream-contract"] == "file-transfer-websocket.md"
                   and [p["name"] for p in stream["parameters"]] == ["runId"],
                   "stream contract")
    checks.require((ROOT / "docs/contracts/file-transfer-websocket.md").is_file(), "stream doc")
    for name, minimum in [("KoalaAPITests", 17), ("KoalaTransferTests", 33)]:
        text = (evidence / f"{name}.txt").read_text()
        checks.require("passed after" in text and "failed" not in text.split("Test run with")[-1],
                       f"{name} passed")
    print(f"W04A2B2 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
