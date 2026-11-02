#!/usr/bin/env python3
"""MAC05: validate test-c25-mac.sh's evidence (C25's `--wait` on macOS).

Each timed call (calls.tsv: label, start ms, end ms, exit) is matched to its
audit record: `vm.started` for a start, `vm.stopped` for a stop, the one
recorded after the call began that is nearest its return. (The record carries
the manager's internal start or stop operation, not the API operation the CLI
waits on, so it can't be matched by ID; calls are a second apart.) The lag is
the CLI's return less that record's time. The record is written when the log
producer records the operation, which can be after the operation has
succeeded, so a lag can be negative: the CLI returned before the record. The
durations, the same VM and manager with only the CLI changed, are the direct
comparison. Prints one PASS or FAIL line per check and a RESULT line.
"""
import json
import statistics
import sys
from datetime import datetime
from pathlib import Path

OLD_POLLS_MS = [0, 250, 750, 1750, 3750, 5750, 7750, 9750]  # before C25: the gap doubled to 2 s
AFTER_START_BOUND_MS = 150  # C25's AC3 bound
# A call's duration also covers the CLI starting, its POST and its last poll:
# 109-163 ms here. The old poll times are 0.5-2 s apart, so 250 ms still
# places each duration on one of them.
OLD_POLL_SLACK_MS = 250


class Checks:
    def __init__(self):
        self.passed = self.failed = 0

    def require(self, ok, message):
        print(("PASS " if ok else "FAIL ") + message)
        if ok:
            self.passed += 1
        else:
            self.failed += 1


def events(path):
    out, kind = [], None
    for line in path.read_text().splitlines():
        if line.startswith("event: "):
            kind = line[7:]
        elif line.startswith("data: ") and kind:
            data = json.loads(line[6:])
            stamp = datetime.fromisoformat(data["recordedAt"].replace("Z", "+00:00"))
            out.append((kind, int(stamp.timestamp() * 1000)))
            kind = None
    return out


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    calls = [line.split("\t") for line in (evidence / "calls.tsv").read_text().splitlines()]
    calls = [(label, int(t0), int(t1), int(code)) for label, t0, t1, code in calls]
    audit = events(evidence / "events.raw")
    checks.require(all(code == 0 for _, _, _, code in calls),
                   f"every CLI call exited 0 ({len(calls)} calls): "
                   + ", ".join(f"{l}={c}" for l, _, _, c in calls if c != 0))

    rows = {}  # (side, op) -> [(duration, lag)]
    unmatched = []
    for label, t0, t1, _ in calls:
        parts = label.split("-")
        if len(parts) != 3 or parts[0] not in ("before", "after"):
            continue
        side, op, _ = parts
        kind = "vm.started" if op == "start" else "vm.stopped"
        records = sorted((abs(ms - t1), ms) for k, ms in audit if k == kind and t0 <= ms <= t1 + 500)
        if not records:
            unmatched.append(label)
            continue
        record = records[0][1]
        rows.setdefault((side, op), []).append((t1 - t0, t1 - record, record - t0))
    checks.require(not unmatched, "each start and stop has its audit record (after the call began, within 500 ms of its return)"
                   + (f": {unmatched}" if unmatched else ""))
    for key in [("before", "start"), ("after", "start"), ("before", "stop"), ("after", "stop")]:
        checks.require(len(rows.get(key, [])) == 10, f"ten {key[0]}-C25 {key[1]}s measured: {len(rows.get(key, []))}")

    def summary(key):
        values = rows.get(key, [])
        lags = sorted(lag for _, lag, _ in values)
        durations = sorted(d for d, _, _ in values)
        return lags, durations

    for key in rows:
        lags, durations = summary(key)
        print(f"INFO {key[0]} {key[1]}: duration ms {durations}; lag after the record ms {lags}; "
              f"median duration {statistics.median(durations):.0f}, median lag {statistics.median(lags):.0f}")

    after_start_lags, _ = summary(("after", "start"))
    # One-sided: the CLI must return no later than the bound after the record.
    # A negative lag is the record written after the operation succeeded (the
    # log producer's delay), not the CLI being late.
    checks.require(after_start_lags and max(after_start_lags) <= AFTER_START_BOUND_MS,
                   f"after C25, every start --wait returns within {AFTER_START_BOUND_MS} ms after vm.started "
                   f"(lags {min(after_start_lags) if after_start_lags else None} to {max(after_start_lags) if after_start_lags else None} ms)")

    # Before C25 the CLI returns on its old poll schedule: each start's
    # duration is one of the old poll times plus that poll's request.
    before = rows.get(("before", "start"), [])
    off = [d for d, _, _ in before if not any(0 <= d - p <= OLD_POLL_SLACK_MS for p in OLD_POLLS_MS[1:])]
    checks.require(before and not off,
                   "before C25, every start --wait ends just past an old poll time (0.25, 0.75, 1.75, 3.75 s, ...)"
                   + (f"; off: {off}" if off else ""))
    before_start_lags, _ = summary(("before", "start"))
    checks.require(before_start_lags and statistics.median(before_start_lags) > statistics.median(after_start_lags),
                   "the start's lag after vm.started is shorter after C25 than before (medians)")
    _, before_start_d = summary(("before", "start"))
    _, after_start_d = summary(("after", "start"))
    checks.require(before_start_d and after_start_d and max(after_start_d) < min(before_start_d),
                   f"every start --wait is quicker after C25 than any before (after at most {max(after_start_d) if after_start_d else None} ms, "
                   f"before at least {min(before_start_d) if before_start_d else None} ms)")

    before_stop, _ = summary(("before", "stop"))
    after_stop, _ = summary(("after", "stop"))
    _, before_stop_d = summary(("before", "stop"))
    _, after_stop_d = summary(("after", "stop"))
    checks.require(after_stop_d and before_stop_d and statistics.median(after_stop_d) <= statistics.median(before_stop_d),
                   f"a stop --wait is not slower after C25 (median {statistics.median(after_stop_d) if after_stop_d else None} "
                   f"ms against {statistics.median(before_stop_d) if before_stop_d else None} ms)")

    strays = (evidence / "strays-after.txt")
    checks.require(not strays.exists() or not strays.read_text().strip(), "no worker of this run is left after the manager stops")
    total = checks.passed + checks.failed
    print(f"RESULT: {'PASS' if checks.failed == 0 else 'FAIL'} ({checks.passed}/{total})")
    return 0 if checks.failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
