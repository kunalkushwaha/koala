#!/usr/bin/env python3
"""Independent checks over W08B2 evidence: SSE audit events from a real
manager (follow, Last-Event-ID resume across a SIGKILL, event-gap after
pruning, escaped CLI)."""
import json
import sqlite3
import sys
from pathlib import Path


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W08B2 validation failed: {message}")


def parse(checks, path):
    """Strict SSE: blocks of `field: value` lines, one-line JSON data."""
    text = Path(path).read_text()
    checks.require(text == "" or text.endswith("\n\n"), f"{path.name} ends on an event boundary")
    events = []
    for block in [b for b in text.split("\n\n") if b]:
        if block.startswith(":"):
            continue
        fields = {}
        for line in block.split("\n"):
            name, sep, value = line.partition(": ")
            checks.require(sep and name in ("id", "event", "data") and name not in fields,
                           f"well-formed SSE line {line!r}")
            fields[name] = value
        data = json.loads(fields["data"])
        events.append({"id": int(fields["id"]) if "id" in fields else None,
                       "event": fields.get("event", "message"), "data": data})
    return events


def main():
    evidence = Path(sys.argv[1])
    cli = evidence / "cli"
    checks = Checks()

    follow = parse(checks, evidence / "sse-follow.raw")
    last = int((evidence / "last-id.txt").read_text())
    resumed = parse(checks, evidence / "sse-resumed.raw")
    high_water = int((evidence / "high-water-before-prune.txt").read_text())

    ids = [e["id"] for e in follow]
    checks.require(ids == list(range(1, last + 1)) and last > 0, f"the follower saw 1..{last} in order")
    kinds = {e["event"] for e in follow}
    checks.require({"vm.created", "vm.started", "vm.stopped"} <= kinds, f"lifecycle events followed {kinds}")
    checks.require(all(e["event"] == e["data"]["kind"] and e["id"] == e["data"]["sequence"] for e in follow),
                   "id/event agree with data")

    resumed_ids = [e["id"] for e in resumed]
    checks.require(resumed_ids == list(range(last + 1, high_water + 1)),
                   f"Last-Event-ID {last} resumed with exactly {last + 1}..{high_water} after a SIGKILL")
    checks.require(any(e["event"] == "vm.deleted" for e in resumed), "the removal is in the resumed part")
    checks.require(not any(e["event"] == "event-gap" for e in resumed), "no gap before pruning")

    # After pruning: retained rows and explicit gaps account for every sequence.
    after = parse(checks, evidence / "sse-after-prune.raw")
    db = sqlite3.connect(f"file:{evidence / 'state.sqlite3'}?mode=ro", uri=True)
    retained = [row[0] for row in db.execute("SELECT sequence FROM audit_events ORDER BY sequence")]
    top = db.execute("SELECT seq FROM sqlite_sequence WHERE name='audit_events'").fetchone()[0]
    checks.require([e["id"] for e in after if e["id"] is not None] == retained, "every retained row is streamed")
    gaps = [e["data"] for e in after if e["event"] == "event-gap"]
    checks.require(len(gaps) >= 1, "the pruned rows are reported as an event-gap")
    covered = set(retained)
    for gap in gaps:
        for sequence in range(gap["from"], gap["firstAvailable"]):
            checks.require(sequence not in covered, f"gap {gap} covers only pruned rows")
            covered.add(sequence)
    checks.require(covered == set(range(1, max(covered) + 1)) and max(covered) == top,
                   "rows and gaps together account for every sequence")
    middle = [g for g in gaps if g["from"] > 1]
    checks.require(middle, f"a hole in the middle was detected {gaps}")

    # The CLI: one escaped line per event; JSON objects; typed errors.
    pipe = (cli / "events-pipe.out").read_text().splitlines()
    checks.require(len(pipe) == high_water and all(" vm." in line or " operation." in line or " execution." in line
                                                   or " cleanup." in line for line in pipe),
                   f"the CLI printed one line per event ({len(pipe)})")
    checks.require("\x1b" not in (cli / "events-pipe.out").read_text(), "no raw escape in CLI output")
    json_lines = [json.loads(l) for l in (cli / "events-json.out").read_text().splitlines() if l.strip()]
    checks.require([j["sequence"] for j in json_lines] == list(range(1, high_water + 1)), "--json sequences")
    tty = (cli / "events-tty.raw").read_bytes()
    checks.require(b"vm.created" in tty, "the terminal rendering lists events")
    error = json.loads((evidence / "api" / "err-conflict.json").read_text())
    checks.require(error["error"]["code"] == "INVALID_CURSOR", "a forged events cursor is refused")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    print(f"W08B2 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
