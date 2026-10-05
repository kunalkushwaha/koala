#!/usr/bin/env python3
"""Independent checks over W06C2 evidence: the secret-free broker path on
both profiles (fixture report, worker bootstrap, lsof, broker trace)."""
import json
import re
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W06C2 validation failed: {message}")

    report = json.loads((evidence / "broker" / "report.json").read_text())
    cases = {item["name"]: item for item in report}
    require(set(cases) == {"lean-broker-path", "full-broker-path"}, f"both profiles ran: {sorted(cases)}")
    trace = [json.loads(line) for line in (evidence / "broker-trace.jsonl").read_text().splitlines() if line]
    for name, item in cases.items():
        require(item["passed"], f"{name} passed: {item['detail']}")
        detail = item["detail"]
        require("lookups=0" in detail, f"{name}: zero Keychain lookups: {detail}")
        require("reached=0 refused=0 clean=0" in detail, f"{name}: broker reached, others refused, guest clean: {detail}")
        bootstrap = json.loads(item["observations"]["bootstrap"])
        descriptors = bootstrap["descriptors"]
        require("secret-input" not in descriptors and descriptors.get("network-packet") == 12,
                f"{name}: no delivery descriptor, a network descriptor: {descriptors}")
        lsof = item["observations"]["lsof"]
        require(re.search(r"\s12u\s+unix\s", lsof), f"{name}: the worker holds fd 12 as a unix socket")
        require(not re.search(r"\s11u\s", lsof), f"{name}: the worker holds no fd 11 (secret input)")
        marker = item["observations"]["marker"]
        hits = [t for t in trace if marker in t["path"]]
        require(len(hits) == 1 and hits[0]["listener"] == "broker" and hits[0]["peer"] == "127.0.0.1"
                and hits[0]["path"] == f"/token?m={marker}",
                f"{name}: exactly one broker request from loopback carried the marker: {hits}")
    require(all(t["listener"] == "broker" for t in trace), f"the ungranted listener received nothing: {trace}")
    require(len(trace) == 2, f"the broker received exactly the two granted requests: {trace}")
    require((evidence / "helpers-after.txt").read_text().split() == [], "no helper remains")
    print(f"W06C2 validation passed: {count} checks")


if __name__ == "__main__":
    main()
