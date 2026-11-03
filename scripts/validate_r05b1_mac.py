#!/usr/bin/env python3
"""MAC08: validate test-r05b1-mac.sh's evidence, one lean kernel per run.

    validate_r05b1_mac.py EVIDENCE            one run's checks
    validate_r05b1_mac.py --compare KATA OURS the two kernels side by side

Bounds, set before the first run: every functional step passes; no CPU
vulnerability the guest reports is "Vulnerable"; ours starts no more than
100 ms slower than Kata's at the median (C25's poll, the resolution of
`start --wait`). Changed after the first run (MAC08's record): a guest kernel
can't mitigate spec_store_bypass on arm64 when the CPU it sees has no SSBS
(no firmware workaround in the guest either; Kata's kernel reports it too),
so that one is INFO when `ssbs` is absent; the compare mode requires ours to
report no vulnerability worse than Kata's. Memory is reported, not judged: 6.18's 8 MB readahead is
R05B2's fix (L18). Prints one PASS or FAIL line per check and a RESULT line.
"""
import re
import statistics
import sys
from pathlib import Path

START_SLACK_MS = 100


class Checks:
    def __init__(self):
        self.passed = self.failed = 0

    def require(self, ok, message):
        print(("PASS " if ok else "FAIL ") + message)
        if ok:
            self.passed += 1
        else:
            self.failed += 1

    def result(self):
        total = self.passed + self.failed
        print(f"RESULT: {'PASS' if self.failed == 0 else 'FAIL'} ({self.passed}/{total})")
        return 0 if self.failed == 0 else 1


def read(path):
    return path.read_text() if path.exists() else ""


def pct(values, q):
    values = sorted(values)
    if not values:
        return None
    index = min(len(values) - 1, max(0, round(q * (len(values) - 1))))
    return values[index]


def facts(evidence):
    starts = []
    for line in read(evidence / "starts.tsv").splitlines():
        _, n, ms, code, kernel = (line.split("\t") + [""])[:5]
        starts.append((int(ms), int(code), float(kernel) if kernel else None))
    results = dict(line.split(" ", 1) for line in read(evidence / "results.txt").splitlines() if " " in line)
    memory = {}
    for line in read(evidence / "meminfo.txt").splitlines():
        m = re.match(r"(boot\d) (at\d+) (\w+):\s+(\d+) kB", line)
        if m:
            memory.setdefault((m.group(1), m.group(2)), {})[m.group(3)] = int(m.group(4))
    used = [(v["MemTotal"] - v["MemAvailable"]) / 1024 for v in memory.values() if "MemAvailable" in v]
    cached = [v.get("Cached", 0) / 1024 for v in memory.values()]
    info = read(evidence / "guest-info.txt")
    readahead = sorted(set(re.findall(r"read_ahead_kb=(\d+)", info)))
    return {
        "label": read(evidence / "label.txt").strip(),
        "kernel": read(evidence / "lean-kernel.sha256").split(" ")[0][:12],
        "starts": starts, "results": results, "used": used, "cached": cached,
        "readahead": readahead, "info": info, "vulns": read(evidence / "vulnerabilities.txt"),
        "samples": len(memory),
    }


def run(evidence):
    checks = Checks()
    f = facts(evidence)
    print(f"INFO kernel {f['label']} sha256 {f['kernel']}…; {read(evidence / 'lean-kernel.file').strip()[:70]}")
    checks.require(f["results"].get("create") == "0" and f["results"].get("warm-start") == "0",
                   "the lean VM is created and boots")
    starts = f["starts"]
    checks.require(len(starts) == 20 and all(code == 0 for _, code, _ in starts),
                   f"20 timed starts, each exit 0 ({len(starts)})")
    kernels = [k for _, _, k in starts if k is not None]
    checks.require(len(kernels) == len(starts) and len(kernels) > 0,
                   f"each start's console has the kernel's boot line ({len(kernels)}/{len(starts)})")
    if starts:
        ms = [m for m, _, _ in starts]
        print(f"INFO start ms p50 {pct(ms, .5)} p95 {pct(ms, .95)}; all {sorted(ms)}")
    if kernels:
        print(f"INFO kernel boot s p50 {pct(kernels, .5):.3f} p95 {pct(kernels, .95):.3f}")
    checks.require(f["samples"] == 9, f"nine memory samples (three boots at 30, 60, 120 s): {f['samples']}")
    if f["used"]:
        print(f"INFO guest used (MemTotal-MemAvailable) MiB median {statistics.median(f['used']):.1f}; "
              f"Cached median {statistics.median(f['cached']):.1f}")
    print(f"INFO readahead_kb {f['readahead']}")
    print("INFO " + " | ".join(l.strip() for l in f["info"].splitlines() if l.startswith(("Features", "6.", "/sys"))))
    no_ssbs = "ssbs" not in f["info"].split()
    vulnerable = [l for l in f["vulns"].splitlines() if "Vulnerable" in l
                  and not (no_ssbs and l.startswith("spec_store_bypass:"))]
    if no_ssbs and "spec_store_bypass: Vulnerable" in f["vulns"]:
        print("INFO spec_store_bypass: Vulnerable, and the CPU the guest sees has no SSBS: "
              "not mitigable from a guest kernel here")
    checks.require(f["vulns"].strip() and not vulnerable,
                   "no CPU vulnerability the guest reports is \"Vulnerable\""
                   + (f": {vulnerable}" if vulnerable else ""))
    for step in ("func.start", "func.exec", "func.dns", "func.tcp", "func.cp-in", "func.cp-guest-sum",
                 "func.cp-out", "func.cp-same", "rm"):
        checks.require(f["results"].get(step) == "0", f"{step} ({f['results'].get(step)})")
    # MAC09: the full VM's part, when the run had it.
    if (evidence / "full-starts.tsv").exists():
        full = [line.split("\t") for line in read(evidence / "full-starts.tsv").splitlines()]
        ms = [int(r[2]) for r in full]
        expected = int(read(evidence / "full-expected.txt").strip() or 5)
        checks.require(f["results"].get("full.create") == "0" and len(full) == expected and all(r[3] == "0" for r in full),
                       f"the full VM is created and starts {expected} times, each exit 0 ({len(full)})")
        print(f"INFO full start ms p50 {pct(ms, .5)} p95 {pct(ms, .95)} all {sorted(ms)}")
        info = read(evidence / "full-info.txt")
        print("INFO full: " + " | ".join(l.strip() for l in info.splitlines()))
        # The CLI's "execution …" lines surround the state in the saved output.
        states = {"running", "degraded", "starting", "initializing", "maintenance", "stopping", "offline"}
        state = next((l.strip() for l in read(evidence / "full-system-state.txt").splitlines()
                      if l.strip() in states), read(evidence / "full-system-state.txt").strip())
        checks.require(state == "running", f"the full guest's systemd is running: {state!r}")
        checks.require(f["results"].get("full.docker") == "0", f"Docker runs a container in the full guest ({f['results'].get('full.docker')})")
    expect = read(evidence / "expect-koala-init.txt").strip()
    if expect in ("yes", "no"):
        lean_ra = set(f["readahead"])
        want = {"128"} if expect == "yes" else {"8192"}
        checks.require(lean_ra == want, f"the lean boot disks' readahead is {sorted(want)} KB (koala-init {expect}): {sorted(lean_ra)}")
        if (evidence / "full-info.txt").exists():
            full_ra = set(re.findall(r"read_ahead_kb=(\d+)", read(evidence / "full-info.txt")))
            checks.require(full_ra == want, f"the full boot disks' readahead is {sorted(want)} KB (koala-init {expect}): {sorted(full_ra)}")
    strays = read(evidence / "strays-after.txt").strip()
    checks.require(not strays, "no worker of this run is left after the manager stops")
    return checks.result()


def compare(kata_dir, ours_dir):
    checks = Checks()
    kata, ours = facts(kata_dir), facts(ours_dir)
    rows = []
    for name, f in ((kata["label"] or "first", kata), (ours["label"] or "second", ours)):
        ms = [m for m, _, _ in f["starts"]]
        k = [x for _, _, x in f["starts"] if x is not None]
        rows.append((name, f["kernel"], pct(ms, .5), pct(ms, .95), pct(k, .5) if k else None,
                     statistics.median(f["used"]) if f["used"] else None,
                     statistics.median(f["cached"]) if f["cached"] else None, ",".join(f["readahead"])))
    print("INFO | kernel | sha256 | start p50 | p95 | kernel boot p50 | guest used MiB | Cached MiB | readahead KB |")
    for r in rows:
        print("INFO | " + " | ".join("-" if v is None else (f"{v:.3f}" if isinstance(v, float) and v < 10 else
                                                            f"{v:.1f}" if isinstance(v, float) else str(v)) for v in r) + " |")
    def statuses(text):
        return dict(l.split(": ", 1) for l in text.splitlines() if ": " in l)
    ks, os_ = statuses(kata["vulns"]), statuses(ours["vulns"])
    worse = [f"{name}: {os_[name]} (Kata: {ks.get(name)})" for name in os_
             if "Vulnerable" in os_[name] and "Vulnerable" not in (ks.get(name) or "Vulnerable")]
    checks.require(os_ and not worse, "ours reports no CPU vulnerability worse than Kata's kernel"
                   + (f": {worse}" if worse else ""))
    k50, o50 = rows[0][2], rows[1][2]
    checks.require(k50 is not None and o50 is not None and o50 <= k50 + START_SLACK_MS,
                   f"ours starts no more than {START_SLACK_MS} ms slower than Kata's at the median ({o50} vs {k50} ms)")
    return checks.result()


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--compare":
        sys.exit(compare(Path(sys.argv[2]), Path(sys.argv[3])))
    sys.exit(run(Path(sys.argv[1])))
