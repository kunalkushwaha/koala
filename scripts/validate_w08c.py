#!/usr/bin/env python3
"""Independent checks over W08C evidence: noisy real lean and full guests,
quotas, crash and reconnect, disposable deletion, a real expiry boundary,
SSE correlation, resource bounds and canary scans."""
import base64
import json
import re
import sqlite3
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import validate_w08a1  # noqa: E402

TAIL = b" abcdefghijklmnopqrstuvwxyz0123456789"
JOB_OUT = b"".join(b"L%06d \x1b[2J\x01\xffGUEST-CANARY-%06d" % (i, i) + TAIL + b"\n" for i in range(60000))
JOB_ERR = b"".join(b"E%06d \x1b]0;title\x07\n" % i for i in range(2000))
BURST = b"".join(b"B%06d \x1b[1m\xff abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ\n" % i for i in range(28000))
SLOW = b"".join(b"S%04d \x1b[7mrev\x1b[0m\n" % i for i in range(150))
GAP_REASONS = {"evicted", "missing", "dropped", "quota"}


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W08C validation failed: {message}")


def runs(entries, channel):
    """Retained byte runs between gaps, plus the gaps, in order."""
    out, gaps, current = [], [], b""
    for entry in entries:
        if entry.get("channel") != channel:
            continue
        if "gap" in entry:
            if current: out.append(current); current = b""
            gaps.append(entry["gap"])
        else:
            current += base64.b64decode(entry["data"])
    if current: out.append(current)
    return out, gaps


def faithful(checks, label, entries, channel, expected, require_complete=False):
    """Every retained run is an exact substring of the output, in order;
    every gap is explicit with a known reason."""
    pieces, gaps = runs(entries, channel)
    offset = 0
    for piece in pieces:
        found = expected.find(piece, offset)
        checks.require(found >= 0, f"{label}: a retained run ({len(piece)} bytes) is exact and in order")
        offset = found + len(piece)
    checks.require(all(g["reason"] in GAP_REASONS for g in gaps), f"{label}: gap reasons {gaps[:3]}")
    retained = sum(map(len, pieces))
    if require_complete:
        checks.require(not gaps and retained == len(expected), f"{label}: complete and gap-free")
    if retained < len(expected):
        checks.require(gaps, f"{label}: missing bytes ({len(expected) - retained}) are explicit gaps")
    return retained, gaps


def main():
    evidence, canary_file = Path(sys.argv[1]), Path(sys.argv[2])
    api, cli = evidence / "api", evidence / "cli"
    checks = Checks()

    def body(name): return json.loads((api / f"{name}.json").read_text())
    def status(name): return int((api / f"{name}.status").read_text())

    job_vm, job_run, job_exec, full, full_run, burst, slow, lean = (evidence / "ids.txt").read_text().split()

    # AC1/AC3: the lean job over its per-run budget; its VM and disk deleted.
    job = body("job-op")
    checks.require(job["state"] == "succeeded" and job["result"]["executionState"] == "completed",
                   "the noisy job completed")
    checks.require(status("job-vm") == 404, "the disposable VM is gone from the API after cleanup")
    checks.require("No such file" in (evidence / "job-storage-after.txt").read_text()
                   or (evidence / "job-storage-after.txt").read_text().strip() == "", "its storage is gone")
    checks.require(status("job-exec") == 200 and body("job-exec")["exitCode"] == 0,
                   "the execution result survives deletion")
    page = body("job-logs")
    out_retained, out_gaps = faithful(checks, "job stdout", page["entries"], "stdout", JOB_OUT)
    faithful(checks, "job stderr", page["entries"], "stderr", JOB_ERR)
    checks.require(any(g["reason"] == "evicted" and g["first"] == 1 for g in out_gaps),
                   f"the per-run budget evicted the oldest output with an explicit gap: {out_gaps[:4]}")
    checks.require(page["truncated"] is True and 0 < out_retained <= 2 << 20,
                   f"retained {out_retained} bytes within the 2 MiB run budget")
    tty = (cli / "job-logs-tty.raw").read_bytes()
    checks.require(b"\x1b[2J" not in tty and b"\x1b]0" not in tty and b"\x07" not in tty
                   and b"\\u{1b}[2J" in tty, "the terminal never receives guest controls")

    # AC1/AC2: the full VM burst (fast follower), slow exec across the
    # manager kill, and the worker kill after the results.
    fast = [json.loads(l) for l in (evidence / "burst-fast.ndjson").read_text().splitlines() if l.strip()]
    faithful(checks, "burst fast follower", fast, "stdout", BURST)
    checks.require(fast and fast[-1].get("type") == "end", "the fast follower ended explicitly")
    pages = json.loads((evidence / "full-pages.json").read_text())
    burst_entries = [e for p in pages["burst"] if p["status"] == 200 for e in p["page"]["entries"]]
    slow_entries = [e for p in pages["slow"] if p["status"] == 200 for e in p["page"]["entries"]]
    retained, gaps = faithful(checks, "burst pages", burst_entries, "stdout", BURST)
    checks.require(retained > 0, f"burst retained {retained} of {len(BURST)} bytes; gaps {Counter(g['reason'] for g in gaps)}")
    faithful(checks, "slow across the manager kill", slow_entries, "stdout", SLOW, require_complete=True)
    checks.require(body("burst-after")["state"] == "completed" and body("slow-after")["state"] == "completed",
                   "results survive the worker kill")
    after = json.loads((cli / "inspect-full-after.out").read_text())
    checks.require(after["observedState"] == "Failed", "the killed worker's VM is Failed")
    stalled = json.loads((evidence / "burst-stalled.json").read_text())
    checks.require(stalled["closed"] and stalled["receivedAfterStall"] < 8 << 20,
                   f"the stalled follower was bounded and closed {stalled}")
    pipe = (cli / "logs-slow-pipe.out").read_text()
    checks.require("\x1b" not in pipe and "S0149 \\u{1b}[7mrev" in pipe, "CLI pipe output escaped")

    # AC2: resources and the unrelated VM during the noise.
    samples = json.loads((evidence / "samples" / "samples.json").read_text())
    rss = [s["rssKB"] for s in samples if "rssKB" in s]
    fds = [s["fds"] for s in samples if "fds" in s]
    quiet = [s["quietExecSeconds"] for s in samples if "quietExecSeconds" in s]
    system = [s["systemSeconds"] for s in samples if "systemSeconds" in s]
    checks.require(len(samples) >= 10 and rss and fds and quiet, f"{len(samples)} samples")
    checks.require(max(rss) < 1_500_000, f"manager RSS bounded (max {max(rss)} KB)")
    checks.require(max(fds) - min(fds) < 200, f"manager FDs bounded ({min(fds)}..{max(fds)})")
    checks.require(all(s.get("quietExecStatus") == 202 and s.get("quietExecState") == "completed"
                       for s in samples if "quietExecSeconds" in s),
                   "every probe exec on the unrelated VM completed")
    checks.require(sorted(quiet)[len(quiet) // 2] < 2.0 and max(quiet) < 10.0,
                   f"the unrelated VM's execs stayed responsive (median {sorted(quiet)[len(quiet)//2]:.2f}s, max {max(quiet):.2f}s)")
    checks.require(max(system) < 2.0, f"the API stayed responsive (max {max(system):.3f}s)")
    spool = [s["spoolBytes"] for s in samples]
    checks.require(max(spool) <= (3 << 20) + (1 << 20), f"spool disk usage bounded (max {max(spool)})")

    # Budgets: the independent inventory of the mid-run spool.
    mid = evidence / "mid"
    mid.mkdir(exist_ok=True)
    (mid / "state").mkdir(exist_ok=True)
    (mid / "state" / "state.sqlite3").write_bytes((evidence / "state-mid.sqlite3").read_bytes())
    if not (mid / "logs").exists():
        (mid / "logs").symlink_to(evidence / "logs-mid")
    validate_w08a1.inventory(checks, mid, "mid", payloads=False)
    db = sqlite3.connect(f"file:{mid / 'state' / 'state.sqlite3'}?mode=ro", uri=True)
    total = db.execute("SELECT sum(retained_bytes) FROM log_streams").fetchone()[0] or 0
    checks.require(total <= 3 << 20, f"total retained {total} within the 3 MiB total budget")
    for run, size in db.execute("SELECT run_id, sum(retained_bytes) FROM log_streams GROUP BY run_id"):
        checks.require(size <= 2 << 20, f"run {run} retained {size} within 2 MiB")
    # The total budget was crossed: the completed job (the only eligible
    # run) lost more after it finished, and the live run lost nothing.
    job_mid = db.execute("SELECT coalesce(sum(retained_bytes), 0) FROM log_streams "
                         "WHERE run_id = ? AND execution_id = ? AND channel = 'stdout'",
                         (job_run, job_exec)).fetchone()[0]
    checks.require(job_mid < out_retained,
                   f"the total budget evicted the completed job's output ({out_retained} -> {job_mid} bytes)")
    checks.require(status("lean-fill") == 202 and body("lean-fill-result")["state"] == "completed",
                   "the quiet VM's fill exec completed")
    checks.require(total > 0 and job_mid < out_retained, "the runs crossed the total budget")
    live_evicted = db.execute("SELECT count(*) FROM log_gaps g JOIN log_streams s ON s.id = g.stream_id "
                              "WHERE s.run_id = ? AND g.reason = 'evicted'", (full_run,)).fetchone()[0]
    checks.require(live_evicted == 0, f"nothing was evicted from the live full run ({live_evicted} gaps)")
    lean_evicted = db.execute("SELECT count(*) FROM log_gaps g JOIN log_streams s ON s.id = g.stream_id "
                              "WHERE s.vm_id = ? AND g.reason = 'evicted'", (lean,)).fetchone()[0]
    checks.require(lean_evicted == 0, f"nothing was evicted from the live quiet VM ({lean_evicted} gaps)")

    # AC3: before expiry the job's log metadata answers; after one real hour
    # plus a prune it is 410, while the execution result remains.
    checks.require(status("job-logs-before-expiry") == 200, "logs answer before expiry")
    if (evidence / "expiry-skipped.txt").exists():
        # KOALA_W08C_FAST: iteration only; the full run is the evidence.
        print("W08C FAST MODE: the real expiry boundary was skipped; not task evidence")
    else:
        elapsed = int((evidence / "expiry-checked-at.txt").read_text()) - int((evidence / "job-done-at.txt").read_text())
        checks.require(elapsed >= 3600, f"the expiry check ran {elapsed}s after the job")
        checks.require(status("job-logs-expired") == 410
                       and body("job-logs-expired")["error"]["code"] == "RETENTION_EXPIRED",
                       "after expiry the API reports RETENTION_EXPIRED, not empty output")
        checks.require(status("job-exec-after-expiry") == 200, "the execution result outlives log expiry")

    # AC4: SSE correlation, read before the expiry wait (audit events follow
    # the 1 h completed retention).
    def sse(name):
        parsed = []
        for block in [b for b in (evidence / name).read_text().split("\n\n") if b and not b.startswith(":")]:
            fields = dict(line.split(": ", 1) for line in block.split("\n"))
            parsed.append((fields.get("event"), json.loads(fields["data"])))
        return parsed
    events = sse("events-before-expiry.raw")
    checks.require(events and events[0][0] != "event-gap", "nothing had expired before the wait")
    terminal = Counter(d.get("executionId") for k, d in events if k == "execution.terminal")
    for execution in (job_exec, burst, slow):
        checks.require(terminal[execution] == 1, f"execution.terminal once for {execution}")
    checks.require(any(k == "vm.failed" and d.get("vmId") == full for k, d in events), "the worker loss is audited")
    checks.require(any(k == "cleanup.completed" and d.get("vmId") == job_vm for k, d in events),
                   "the job's cleanup is audited")
    job_sequences = [d["sequence"] for k, d in events if d.get("vmId") == job_vm and "sequence" in d]
    checks.require(job_sequences, "the job's events carry sequences")
    if not (evidence / "expiry-skipped.txt").exists():
        # MAC04: after the hour the job's logs have expired, but its audit
        # rows are kept: since W08D1 `logs.completedRetentionHours` sets only
        # log segments, and audit rows follow `audit.retentionDays` (30 days
        # by default, at least 1). They are served as before the wait.
        after = sse("events.raw")
        checks.require(after and after[0][0] != "event-gap",
                       f"the audit trail has no gap after the hour: {after[0] if after else None}")
        kept = [d["sequence"] for k, d in after if d.get("vmId") == job_vm and "sequence" in d]
        checks.require(kept == job_sequences, "the job's audit events are still served after the hour")

    # AC4: canaries.
    canary = canary_file.read_bytes()
    checks.require(len(canary) > 20, "a host canary was planted")
    scanned = 0
    for path in evidence.rglob("*"):
        if path.is_file():
            data = path.read_bytes()
            scanned += 1
            checks.require(canary not in data, f"host canary absent from {path.relative_to(evidence)}")
    checks.require(scanned > 50, f"scanned {scanned} evidence files")
    # Guest output carries numbered canaries; the job's own command line (in
    # the stored spec) holds only the printf format "GUEST-CANARY-%06d".
    produced = re.compile(rb"GUEST-CANARY-[0-9]{6}")
    raw = (evidence / "state-raw.bin").read_bytes()
    checks.require(not produced.search(raw) and not produced.search((evidence / "state-final.sqlite3").read_bytes()),
                   "guest bytes never enter SQLite")
    segment_hits = sum(bool(produced.search(p.read_bytes())) for p in (evidence / "logs-mid").glob("*.seg"))
    checks.require(segment_hits > 0, "guest canary bytes are stored only in spool segments")
    lean_state = json.loads((cli / "inspect-lean-before-stop.out").read_text())["observedState"]
    checks.require(lean_state == "Running" and (evidence / "lean-worker-before-stop.txt").read_text().strip(),
                   f"the quiet VM stayed Running with its worker through the hour ({lean_state})")
    for name in ["rm-full", "stop-lean", "rm-lean", "stop-final"]:
        checks.require(int((cli / f"{name}.exit").read_text()) == 0, f"{name} succeeded: {(cli / f'{name}.err').read_text()[:200]}")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    print(f"W08C validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
