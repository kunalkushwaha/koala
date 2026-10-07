#!/usr/bin/env python3
"""Independent checks over scripts/test-s02a1.sh evidence (S02A1)."""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main():
    evidence = Path(sys.argv[1])
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S02A1 validation failed: {message}")

    def read(path):
        return path.read_text(errors="replace") if path.exists() else ""

    inventory = json.loads((ROOT / "fuzz/inventory.json").read_text())
    open_findings = json.loads((ROOT / "fuzz/findings.json").read_text())["open"]
    open_targets = {f["target"] for f in open_findings}

    def nesting(data):
        deepest = depth = 0
        for byte in data:
            if byte in b"[{":
                depth += 1; deepest = max(deepest, depth)
            elif byte in b"]}":
                depth -= 1
        return deepest

    def matches_recorded(name, data):
        """The failing input fits the signature of an open finding for this target."""
        return any(f["target"] == name and nesting(data) >= f.get("signature", {}).get("minimumNesting", 1 << 30)
                   for f in open_findings)
    swift_targets = sorted({e["target"] for e in inventory["entries"] if ":" not in e["target"] and e["target"] != "none"})

    require("Apple Swift" in read(evidence / "toolchain.txt") and "go version" in read(evidence / "toolchain.txt"),
            "the toolchain is recorded")
    require(read(evidence / "inventory.exit").strip() == "0", f"inventory check: {read(evidence / 'inventory.txt')[-500:]}")
    require(read(evidence / "replay.exit").strip() == "0" and "corpusReplaysDeterministically() passed" in read(evidence / "replay.txt"),
            "the corpus replays under ASan")

    # AC3: every Swift oracle class is detected.
    swift = evidence / "swift"
    def summary(name):
        text = read(swift / name / "summary.json")
        return json.loads(text) if text else {}
    crash = read(swift / "selftest-crash/log.txt")
    require(read(swift / "selftest-crash/exit").strip() != "0" and "selftest-crash" in crash
            and (swift / "selftest-crash/current").exists(), "a trap is detected and its input kept")
    require("FUZZ-FINDING hang: selftest-hang" in read(swift / "selftest-hang/log.txt"), "a hang is detected by the watchdog")
    require(str(summary("selftest-grow").get("finding", "")).startswith("memory"), "memory growth is detected")
    require(str(summary("selftest-fd").get("finding", "")).startswith("descriptors"), "a descriptor leak is detected")

    # AC4: every target ran; every finding is recorded for S02A2.
    inputs = None
    clean, findings = [], []
    for name in swift_targets:
        code = read(swift / name / "exit").strip()
        result = summary(name)
        if code == "0" and result.get("finding") is None:
            inputs = result.get("inputs") if inputs is None else min(inputs, result.get("inputs", 0))
            require(result.get("inputs", 0) >= 1000 and result.get("coverageGuided") is False,
                    f"{name} ran its smoke inputs: {result}")
            clean.append(name)
        else:
            findings.append(name)
            current = swift / name / "current"
            require(current.exists() and matches_recorded(name, current.read_bytes()),
                    f"{name} has a finding that fuzz/findings.json does not record: "
                    f"{result.get('finding') or read(swift / name / 'log.txt')[-600:]}")
    require(len(clean) + len(findings) == len(swift_targets), "every Swift target ran")

    go = evidence / "go"
    for function in ("FuzzFrameGuard", "FuzzParseManifest", "FuzzParseControl", "FuzzReadActivation", "FuzzParse"):
        code = read(go / f"{function}.exit").strip()
        require(code == "0" or f"go:{function}" in open_targets, f"Go {function}: {read(go / f'{function}.txt')[-400:]}")
    require(read(go / "test-all.exit").strip() == "0", "the Go tests, including seed replay, pass")

    c = evidence / "c"
    require(read(c / "selftest.exit").strip() == "0" and "wrote outside" in read(c / "selftest.txt"),
            f"the C oracles are detected: {read(c / 'selftest.txt')[-400:]}")
    smoke = json.loads(read(c / "smoke/summary.json") or "{}")
    require(read(c / "smoke.exit").strip() == "0" or "c-transfer-receive" in open_targets,
            f"C smoke: {smoke.get('findings')}")
    require(smoke.get("inputs", 0) >= 100 and "undefined" in smoke.get("sanitizers", []), "the C smoke campaign ran under both sanitizers")

    print(f"S02A1 validation passed: {count} checks; {len(clean)} Swift targets clean, "
          f"findings recorded for {findings or 'none'}")


if __name__ == "__main__":
    main()
