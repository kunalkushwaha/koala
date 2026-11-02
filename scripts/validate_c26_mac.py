#!/usr/bin/env python3
"""MAC07: validate test-c26-mac.sh's evidence (C26's remembered runtime
verification on macOS). Prints one PASS or FAIL line per check and a RESULT
line.

Bounds, set before the first run: a full start is at least 1 s quicker with
C26 (W09B3 measured about 2.4 s of re-hashing per Mac full start); a lean
start is not slower (its re-hash was about 0.19 s, near `--wait`'s 100 ms
resolution).
"""
import statistics
import sys
from pathlib import Path

KERNEL_SHA = "67bac9f416af4cdc9b151e4ba4962d6515e0ad7acc53816761cf964aa6af6ea0"
FULL_GAIN_MS = 1000


class Checks:
    def __init__(self):
        self.passed = self.failed = 0

    def require(self, ok, message):
        print(("PASS " if ok else "FAIL ") + message)
        if ok:
            self.passed += 1
        else:
            self.failed += 1


def read(path):
    return path.read_text().strip() if path.exists() else ""


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    calls = {}
    for line in read(evidence / "calls.tsv").splitlines():
        label, t0, t1, code = line.split("\t")
        calls[label] = (int(t1) - int(t0), int(code))

    expected_failures = {"tampered-start"}
    bad = [f"{l}={c}" for l, (_, c) in calls.items() if c != 0 and l not in expected_failures]
    checks.require(calls and not bad, f"every CLI call but the tampered start exited 0 ({len(calls)} calls)"
                   + (f": {bad}" if bad else ""))

    groups = {}
    for label, (ms, _) in calls.items():
        parts = label.split("-")
        if len(parts) == 4 and parts[1] == "start" and parts[0] in ("before", "after"):
            groups.setdefault((parts[0], parts[2]), []).append(ms)
    for key in [("before", "lean"), ("after", "lean"), ("before", "full"), ("after", "full")]:
        values = sorted(groups.get(key, []))
        checks.require(len(values) == 10, f"ten {key[0]}-C26 {key[1]} starts measured: {len(values)}")
        if values:
            print(f"INFO {key[0]} {key[1]} start ms {values}; median {statistics.median(values):.0f}")
    for side in ("before", "after"):
        for vm in ("lean", "full"):
            warm = calls.get(f"{side}-warm-start-{vm}")
            if warm:
                print(f"INFO {side} warm-up {vm} start {warm[0]} ms")

    def median(key):
        values = groups.get(key)
        return statistics.median(values) if values else None

    bl, al, bf, af = (median(("before", "lean")), median(("after", "lean")),
                      median(("before", "full")), median(("after", "full")))
    checks.require(bf is not None and af is not None and bf - af >= FULL_GAIN_MS,
                   f"a full start is at least {FULL_GAIN_MS} ms quicker with C26 (median {bf} -> {af} ms)")
    checks.require(bl is not None and al is not None and al <= bl,
                   f"a lean start is not slower with C26 (median {bl} -> {al} ms)")

    before_records = read(evidence / "verified-before.txt")
    print(f"INFO before C26, verified/: {before_records.splitlines()[:1]}")
    after = read(evidence / "verified-after.txt").splitlines()
    directory = after[0] if after else ""
    files = after[1:]
    checks.require(directory.startswith("drwx------ "), f"verified/ is 0700 and the user's: {directory!r}")
    checks.require(len(files) >= 3 and all(f.startswith("-rw------- ") for f in files),
                   f"verified/ holds one 0600 record per runtime file ({len(files)} records)"
                   + ("" if all(f.startswith("-rw------- ") for f in files) else f": {files}"))
    names = [f.rsplit("/", 1)[-1] for f in files]
    checks.require(any(n.endswith("." + KERNEL_SHA) for n in names),
                   "the lean kernel's record is named BUNDLE.BLOB, BLOB its SHA-256")

    tampered = read(evidence / "tampered-file.txt")
    checks.require(bool(tampered), f"the lean kernel was found in the artifact root: {tampered or None}")
    before_stat = read(evidence / "tampered-stat-before.txt").split()
    after_stat = read(evidence / "tampered-stat-after.txt").split()
    checks.require(before_stat[:2] == after_stat[:2] and before_stat[2:] != after_stat[2:],
                   f"the change kept the file's inode and size and moved its times: {before_stat} -> {after_stat}")
    checks.require(read(evidence / "tampered-sha.txt") not in ("", KERNEL_SHA),
                   "the changed kernel no longer has its SHA-256")
    start = calls.get("tampered-start")
    err = read(evidence / "cli" / "tampered-start.err") + read(evidence / "cli" / "tampered-start.out")
    checks.require(start is not None and start[1] != 0,
                   f"the start after the change is refused: exit {start[1] if start else None}: "
                   + " ".join(err.split())[:200])
    checks.require(read(evidence / "restored-sha.txt") == KERNEL_SHA
                   and calls.get("restored-start", (0, 1))[1] == 0,
                   "restored in place, the kernel has its SHA-256 again and the next start succeeds")
    end = read(evidence / "verified-end.txt").splitlines()[1:]
    checks.require(any(l.rsplit("/", 1)[-1].endswith("." + KERNEL_SHA) for l in end),
                   "after the restored start, the kernel's record is there again")

    strays = read(evidence / "strays-after.txt")
    checks.require(not strays, "no worker of this run is left after the manager stops")
    total = checks.passed + checks.failed
    print(f"RESULT: {'PASS' if checks.failed == 0 else 'FAIL'} ({checks.passed}/{total})")
    return 0 if checks.failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
