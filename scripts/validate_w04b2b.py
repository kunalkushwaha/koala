#!/usr/bin/env python3
"""Independent checks over W04B2B evidence: copy reports, ledgers and host trees."""
import hashlib
import json
import os
import re
import sqlite3
import stat
import sys
from pathlib import Path

CASES = ["round-trip", "replacement", "hostile-host-sources", "hostile-guest-trees",
         "host-parent-moved", "client-killed-pull", "client-killed-push-resumed",
         "manager-killed", "worker-stopped"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W04B2B validation failed: {message}")


def tree(root):
    """An independent no-follow description of a tree, without identities."""
    out = {}
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        for name in dirnames + filenames:
            path = Path(dirpath) / name
            st = os.lstat(path)
            rel = str(path.relative_to(root))
            if stat.S_ISLNK(st.st_mode):
                out[rel] = ("link", os.readlink(path))
            elif stat.S_ISDIR(st.st_mode):
                out[rel] = ("dir", stat.S_IMODE(st.st_mode))
            elif stat.S_ISREG(st.st_mode):
                out[rel] = ("file", stat.S_IMODE(st.st_mode),
                            hashlib.sha256(path.read_bytes()).hexdigest())
            else:
                out[rel] = ("other", st.st_mode)
    return out


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    report = json.loads((evidence / "copy" / "copy-report.json").read_text())
    cases = {c["name"]: c for c in report["cases"]}
    for profile in ["lean", "full"]:
        names = [f"{profile}-{c}" for c in CASES]
        checks.require(all(n in cases for n in names), f"{profile}: every case present")
        for name in names:
            checks.require(cases[name]["passed"], f"{name}: {cases[name]['detail']}")
        host = evidence / "copy" / profile / "host"
        source = tree(host / "source")
        checks.require(len(source) >= 10 and any(v[0] == "link" for v in source.values()),
                       f"{profile}: source tree is the supported mixed tree")
        for copy in ["copy", "existing", "resumed-back"]:
            checks.require(tree(host / copy) == source, f"{profile}: {copy} equals the source")
        checks.require(tree(host / "small-back") == tree(host / "small"),
                       f"{profile}: guest replacement round-trips")
        leftovers = [p for p in host.rglob(".koala-transfer-*")]
        checks.require(leftovers == [], f"{profile}: no host staging {leftovers}")
        for absent in ["g-link", "g-fifo", "parent/dest", "parent-moved/dest", "killed/dest",
                       "mk/dest", "ws/dest"]:
            checks.require(not os.path.lexists(host / absent), f"{profile}: {absent} absent")
        checks.require((host / "outside" / "keep").read_bytes() == b"keep"
                       and sorted(os.listdir(host / "outside")) == ["keep"],
                       f"{profile}: outside untouched")

        db = sqlite3.connect(evidence / f"{profile}-state.sqlite3")
        db.row_factory = sqlite3.Row
        rows = db.execute("select t.direction,t.guest_path,t.state,t.error_code,t.manifest_digest,"
                          "o.state as op from file_transfers t join operations o "
                          "on o.id=t.operation_id").fetchall()
        for row in rows:
            checks.require((row["state"] == "completed") == (row["manifest_digest"] is not None)
                           and row["op"] == {"completed": "succeeded", "failed": "failed",
                                             "cancelled": "cancelled"}.get(row["state"]),
                           f"{profile}: ledger row consistent {dict(row)}")
        completed = {(r["direction"], r["guest_path"]) for r in rows if r["state"] == "completed"}
        for expected in [("to-guest", "/work/rt"), ("from-guest", "/work/rt"),
                         ("to-guest", "/work/resumed"), ("from-guest", "/work/resumed")]:
            checks.require(expected in completed, f"{profile}: {expected} completed")
        digests = {r["manifest_digest"] for r in rows if r["guest_path"] in ("/work/resumed",)
                   and r["state"] == "completed"}
        checks.require(len(digests) == 1, f"{profile}: resumed copy agrees on one manifest")
        codes = {(r["guest_path"], r["error_code"]) for r in rows}
        for expected in [("/work/mk", "TRANSFER_INTERRUPTED"), ("/work/g-link", "TRANSFER_INVALID_ENTRY"),
                         ("/work/g-fifo", "TRANSFER_INVALID_ENTRY")]:
            checks.require(expected in codes, f"{profile}: ledger has {expected}")
        checks.require(not any(r["guest_path"].startswith("/work/hostile-") and r["state"] == "completed"
                               for r in rows), f"{profile}: no hostile source completed")
    focused = (evidence / "KoalaTransferTests.txt").read_text()
    for name in ["resumeRightAfterAnEntryCountsThatEntry", "aKilledHelperLeavesOnlyTheExistingDestination",
                 "restartReconcilesCommitsThroughTheWorkerSocket"]:
        checks.require(f"✔ Test {name}() passed" in focused, f"{name} passed")
    agent = Path((evidence / "w04a2a-regression.txt").read_text().strip().splitlines()[-1])
    checks.require("W04A2A validation passed" in (agent / "validator.stdout").read_text(),
                   "agent regression validated")
    for name in ["macos/results.json", "linux/overlay-root.json", "linux/tmpfs-root.json",
                 "linux/tmpfs-user.json"]:
        results = {c["case"]: c for c in json.loads((agent / name).read_text())["cases"]}
        checks.require(all(c["passed"] for c in results.values())
                       and results["receive-host-gone-write"]["passed"]
                       and results["receive-host-gone-eof"]["passed"], f"{name}: agent cases")
    helpers = (evidence / "guest-helper-file.txt").read_text()
    checks.require(helpers.count("statically linked") == 2 and "aarch64" in helpers,
                   "guest helpers are static Linux arm64")
    full = (evidence / "full-swift-test.txt").read_text()
    checks.require(re.search(r"✔ Test run with \d+ tests .* passed", full), "full suite passed")
    print(f"W04B2B validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
