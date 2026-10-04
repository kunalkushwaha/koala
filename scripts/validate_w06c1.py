#!/usr/bin/env python3
"""Independent checks over W06C1 evidence: real-Keychain isolation cases,
guest disk images (guest-controlled) and host residual scans (raw, encoded
and SHA-256 forms)."""
import base64
import hashlib
import json
import os
import re
import sys
import tempfile
from pathlib import Path

CASES = [f"{p}-{c}" for p in ["lean", "full"] for c in [
    "no-grants", "keychain-delivery-exact", "guest-root-abuse-and-recovery",
    "replace-affects-future-starts-only", "delete-before-admission"]]
CHUNK = 64 << 20


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W06C1 validation failed: {message}")


def forms(value):
    raw = value.encode()
    digest = hashlib.sha256(raw).hexdigest()
    return {"raw": raw, "hex": raw.hex().encode(), "HEX": raw.hex().upper().encode(),
            "base64": base64.b64encode(raw).rstrip(b"="), "sha256": digest.encode(),
            "SHA256": digest.upper().encode()}


def scan_file(path, patterns):
    """Chunked search with overlap; returns the labels found."""
    regex = re.compile(b"|".join(re.escape(p) for p in patterns.values()))
    by_bytes = {p: label for label, p in patterns.items()}
    overlap = max(len(p) for p in patterns.values())
    found, tail = set(), b""
    with open(path, "rb") as handle:
        while True:
            block = handle.read(CHUNK)
            if not block:
                break
            window = tail + block
            for match in regex.finditer(window):
                found.add(by_bytes[match.group(0)])
            tail = window[-overlap:]
    return found


def scan_tree(root, patterns, skip):
    hits, files = [], 0
    for dirpath, _, filenames in os.walk(root, followlinks=False):
        for name in filenames:
            path = Path(dirpath) / name
            if path.is_symlink() or not path.is_file() or any(s(path) for s in skip):
                continue
            files += 1
            hits += [f"{path}: {label}" for label in scan_file(path, patterns)]
    return hits, files


def main():
    evidence, runtime_root, canary_file = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    checks = Checks()
    suite = evidence / "isolation"
    report = {c["name"]: c for c in json.loads((suite / "report.json").read_text())}
    checks.require(list(report) == CASES and all(c["passed"] for c in report.values()),
                   f"cases {[(n, c['passed']) for n, c in report.items()]}")
    canaries = json.loads(canary_file.read_text())
    patterns = {f"{name}/{label}": form for name, value in canaries.items()
                for label, form in forms(value).items()}
    with tempfile.TemporaryDirectory() as probe:
        for label, form in patterns.items():
            (Path(probe) / "probe").write_bytes(b"x" + form + b"y")
            checks.require(label in scan_file(Path(probe) / "probe", patterns), f"scanner detects {label}")

    # Guest-controlled storage: the per-run disk images.
    image_report = {}
    for profile in ["lean", "full"]:
        none = report[f"{profile}-no-grants"]["observations"]["images"].split("\n")
        granted = report[f"{profile}-replace-affects-future-starts-only"]["observations"]["images"].split("\n")
        checks.require(none and all(Path(p).exists() for p in none) and granted
                       and all(Path(p).exists() for p in granted), f"{profile}: images retained for scanning")
        found_none = set().union(*(scan_file(p, patterns) for p in none))
        found_granted = set().union(*(scan_file(p, patterns) for p in granted))
        image_report[profile] = {"no-grants": sorted(found_none), "granted": sorted(found_granted)}
        checks.require(found_none == set(), f"{profile}: no-grant guest disk holds no secret bytes {found_none}")
        names = {label.split("/")[0] for label in found_granted}
        checks.require({"db-token", "api-key"} <= names,
                       f"{profile}: the guest's deliberate dump of its own grants is visible {sorted(names)}")
        checks.require("registry" not in names and "db-token-replaced" not in names,
                       f"{profile}: registry and future values never reached the guest {sorted(names)}")

    # Host artifacts: everything else, including state databases and WAL.
    keychain = Path((suite / "keychain-path.txt").read_text())
    images = {Path(p) for profile in ["lean", "full"] for case in ["no-grants", "replace-affects-future-starts-only"]
              for p in report[f"{profile}-{case}"]["observations"]["images"].split("\n")}
    skip = [lambda p: p.resolve() == keychain.resolve(),
            lambda p: p.name in ("writable.ext4", "root.ext4") and "scratch" in p.parts]
    checks.require(keychain.exists() is False or keychain.is_file(), "keychain path recorded")
    for root in [evidence, runtime_root]:
        hits, files = scan_tree(root, patterns, skip)
        checks.require(files > 0 and hits == [], f"host artifacts {root}: {hits[:5]}")
    databases = list(suite.glob("*/state/state.sqlite3*"))
    checks.require(len(databases) >= 4, f"state databases and WAL scanned ({len(databases)})")
    (evidence / "image-scan.json").write_text(json.dumps(
        {"images": sorted(str(p) for p in images), "found": image_report,
         "excluded": [str(keychain), "per-run guest disk images (scanned separately above)"]},
        indent=2, sort_keys=True))
    print(f"W06C1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
