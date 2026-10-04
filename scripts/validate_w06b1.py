#!/usr/bin/env python3
"""Independent checks over W06B1 evidence: suite report, journals and canary scans."""
import base64
import json
import os
import sys
from pathlib import Path

CASES = ["valid-bundle-on-descriptor-11", "late-bundle-refused",
         "missing-grant-before-admission", "secret-free-start"]
TESTS = ["secretBundleRoundTripsAndNeverDescribesValues", "secretBundleRejectsEveryMalformedShape",
         "secretInputAcceptsOnlyItsOwnCompleteBundleInTime", "secretsResolveBeforeAdmissionAndOnlyWhenNamed",
         "secretReferencesMustBeStorableAndAvoidControlPaths"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W06B1 validation failed: {message}")


def forms(value):
    raw = value.encode()
    return {"raw": raw, "hex": raw.hex().encode(), "HEX": raw.hex().upper().encode(),
            "base64": base64.b64encode(raw).rstrip(b"=")}


def scan(root, patterns):
    """Every regular file under root (no links followed), searched for every form."""
    hits, files = [], 0
    for dirpath, _, filenames in os.walk(root, followlinks=False):
        for name in filenames:
            path = Path(dirpath) / name
            if path.is_symlink() or not path.is_file():
                continue
            files += 1
            data = path.read_bytes()
            for label, pattern in patterns.items():
                if pattern in data:
                    hits.append(f"{path}: {label}")
    return hits, files


def main():
    evidence, runtime_root, canary_file = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    checks = Checks()
    tests = "".join((evidence / f"{t}.txt").read_text() for t in
                    ["KoalaConfigurationTests", "KoalaWorkerTests", "KoalaManagerTests"])
    for name in TESTS:
        checks.require(f"✔ Test {name}() passed" in tests, f"{name} passed")
    report = {c["name"]: c for c in json.loads((evidence / "suite" / "report.json").read_text())}
    checks.require(all(name in report and report[name]["passed"] for name in CASES),
                   f"suite cases {[(n, c['passed']) for n, c in report.items()]}")

    # Independent journal reading: kinds and payloads per run.
    def journal(run):
        path = runtime_root / run / "events.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
    valid = [e.get("kind", e.get("type")) for e in journal("run-valid-1")]
    checks.require(valid[:1] == ["secrets-received"] and "secrets-delivered" in valid
                   and "ready" in valid and valid.index("secrets-delivered") < valid.index("ready"),
                   f"valid journal {valid}")
    late = journal("run-late-1")
    checks.require("SECRET_INPUT_INVALID" in json.dumps(late)
                   and "secrets-received" not in json.dumps(late), "late bundle refused")
    checks.require(not (runtime_root / "run-missing-1").exists(), "missing grant spawned nothing")
    bootstrap = json.loads((runtime_root / "run-valid-1" / "bootstrap.json").read_text())
    checks.require(bootstrap["descriptors"].get("secret-input") == 11, "secret run names descriptor 11")
    free = json.loads((runtime_root / "run-secret-free-1" / "bootstrap.json").read_text())
    checks.require("secret-input" not in free["descriptors"], "secret-free run has no secret descriptor")
    free_journal = json.dumps(journal("run-secret-free-1"))
    checks.require('"ready"' in free_journal and "secrets-received" not in free_journal,
                   "secret-free run booted without secrets")

    # The worker's descriptor table while it waited (lsof, captured live).
    lsof = report["valid-bundle-on-descriptor-11"]["observations"]["lsof"]
    eleven = [line for line in lsof.splitlines() if line.split()[3:4] and line.split()[3].startswith("11")]
    checks.require(eleven and "PIPE" in eleven[0], f"descriptor 11 is a pipe: {eleven}")

    # Canary scans: evidence (including captured argv/environment), the
    # runtime root (bootstrap, plan, journal, serial, stderr, process record,
    # sandbox profile) and every state database.
    canaries = json.loads(canary_file.read_text())
    patterns = {f"{name}/{label}": form for name, value in canaries.items()
                for label, form in forms(value).items()}
    # Positive control: the scanner finds every form when it is present.
    import tempfile
    with tempfile.TemporaryDirectory() as probe:
        for label, form in patterns.items():
            (Path(probe) / "probe").write_bytes(b"prefix" + form + b"suffix")
            hits, _ = scan(probe, patterns)
            checks.require(any(hit.endswith(label) for hit in hits), f"scanner detects {label}")
    for root in [evidence, runtime_root]:
        hits, files = scan(root, patterns)
        checks.require(files > 0 and hits == [], f"canary scan {root}: {hits}")
    states = list(evidence.glob("suite/*/state/*"))
    checks.require(any(p.name.endswith(".sqlite3") for p in states), "state databases scanned")
    print(f"W06B1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
