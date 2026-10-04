#!/usr/bin/env python3
"""Independent checks over S01A2 evidence: compiled activations accepted and
activated by the real helper; compiler refusal before any helper."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    report = json.loads((evidence / "report.json").read_text())
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S01A2 validation failed: {message}")

    cases = {c["case"]: c for c in report["cases"]}
    require(set(cases) == {"grants-internet-off", "internet-only", "full-alias-range"}, "all cases ran")
    for case in cases.values():
        require(case["helperPhase"] == "active" and case["helperPID"] > 0,
                f"{case['case']}: the real helper accepted and activated it")
        require(case["digest"].startswith("sha256:") and len(case["digest"]) == 71, f"{case['case']}: digest")
    require(cases["grants-internet-off"]["grants"] == 4 and cases["grants-internet-off"]["aliases"] == 2,
            "port expansion (2+1+1) and two aliases")
    require(cases["internet-only"]["grants"] == 0 and cases["internet-only"]["aliases"] == 0, "no grants")
    require(cases["full-alias-range"]["aliases"] == 254, "the reserved alias range is usable in full")
    require(len({c["digest"] for c in cases.values()}) == 3, "distinct policies have distinct digests")
    require(len({c["helperPID"] for c in cases.values()}) == 3, "each activation ran its own helper")
    refused = report["refused"]
    require(refused.get("pointer") == "/network/allow/0/cidr" and "overlaps" in refused.get("reason", ""),
            f"a LAN over the guest pool is refused by the compiler: {refused}")
    print(f"S01A2 validation passed: {count} checks")


if __name__ == "__main__":
    main()
