#!/usr/bin/env python3
"""Independent checks over W06B2 evidence: guest delivery cases, journals, ledgers
and canary scans (including guest serial output)."""
import base64
import json
import os
import sqlite3
import sys
import tempfile
from pathlib import Path

GUEST_CASES = [f"{profile}-{case}" for profile in ["lean", "full"] for case in [
    "delivered-before-ready", "manager-restart-no-redelivery",
    "restart-resolves-current-value", "revoked-before-admission"]]
CASES = ["valid-bundle-on-descriptor-11", "late-bundle-refused", "missing-grant-before-admission",
         "secret-free-start"] + GUEST_CASES + ["not-tmpfs-fails-before-ready"]
TESTS = ["secretEnvironmentReachesTheHelperEnvironmentNeverArgv", "aBootTornDownDuringStartIsAConfirmedFailure",
         "secretsResolveBeforeAdmissionAndOnlyWhenNamed", "secretBundleRejectsEveryMalformedShape",
         "ociResolverAllowsSharesAndSecretReferences"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W06B2 validation failed: {message}")


def forms(value):
    raw = value.encode()
    return {"raw": raw, "hex": raw.hex().encode(), "HEX": raw.hex().upper().encode(),
            "base64": base64.b64encode(raw).rstrip(b"=")}


def scan(root, patterns):
    hits, files = [], 0
    for dirpath, _, filenames in os.walk(root, followlinks=False):
        for name in filenames:
            path = Path(dirpath) / name
            if path.is_symlink() or not path.is_file():
                continue
            files += 1
            data = path.read_bytes()
            hits += [f"{path}: {label}" for label, pattern in patterns.items() if pattern in data]
    return hits, files


def kinds(runtime_root, run):
    path = runtime_root / run / "events.jsonl"
    if not path.exists():
        return []
    return [json.loads(line).get("kind") for line in path.read_text().splitlines()]


def main():
    evidence, runtime_root, canary_file = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    checks = Checks()
    tests = "".join((evidence / f"{t}.txt").read_text() for t in
                    ["KoalaWorkerTests", "KoalaManagerTests", "KoalaJobsTests"])
    for name in TESTS:
        checks.require(f"✔ Test {name}() passed" in tests, f"{name} passed")
    report = {c["name"]: c for c in json.loads((evidence / "suite" / "report.json").read_text())}
    checks.require(list(report) == CASES and all(c["passed"] for c in report.values()),
                   f"suite cases {[(n, c['passed']) for n, c in report.items()]}")

    for profile in ["lean", "full"]:
        for index in (1, 2):
            run = f"run-{profile}-guest-{index}"
            k = kinds(runtime_root, run)
            order = [k.index(x) if x in k else -1 for x in
                     ["secrets-received", "persistence-probe-ok", "secrets-delivered", "ready"]]
            checks.require(-1 not in order and order == sorted(order) and k.count("secrets-delivered") == 1,
                           f"{run}: delivered once, after the probe and before ready: {k}")
        checks.require(not (runtime_root / f"run-{profile}-guest-3").exists(),
                       f"{profile}: revoked start spawned nothing")
        db = sqlite3.connect(evidence / "suite" / f"{profile}-guest" / "state" / "state.sqlite3")
        runs = [r[0] for r in db.execute("select id from runs order by id")]
        checks.require(runs == [f"run-{profile}-guest-1", f"run-{profile}-guest-2"],
                       f"{profile}: exactly the two authorized runs {runs}")
        executions = db.execute("select count(*) from executions where state='completed'").fetchone()[0]
        checks.require(executions >= 4, f"{profile}: guest checks ran through the manager ({executions})")
    failed = kinds(runtime_root, "run-lean-not-tmpfs-1")
    journal = (runtime_root / "run-lean-not-tmpfs-1" / "events.jsonl").read_text()
    checks.require("SECRET_DELIVERY_FAILED" in journal and "ready" not in failed
                   and "secrets-delivered" not in failed, f"not-tmpfs refused before ready {failed}")
    checks.require(any((runtime_root / f"run-{p}-guest-1" / "serial.log").stat().st_size > 0
                       for p in ["lean", "full"]), "guest serial output captured for scanning")

    canaries = json.loads(canary_file.read_text())
    values = dict(canaries)
    values["rotated"] = "rotated-" + canaries["db-token"]
    patterns = {f"{name}/{label}": form for name, value in values.items()
                for label, form in forms(value).items()}
    with tempfile.TemporaryDirectory() as probe:
        for label, form in patterns.items():
            (Path(probe) / "probe").write_bytes(b"x" + form + b"y")
            hits, _ = scan(probe, patterns)
            checks.require(any(h.endswith(label) for h in hits), f"scanner detects {label}")
    for root in [evidence, runtime_root]:
        hits, files = scan(root, patterns)
        checks.require(files > 0 and hits == [], f"canary scan {root}: {hits[:5]}")
    print(f"W06B2 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
