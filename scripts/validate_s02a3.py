#!/usr/bin/env python3
"""Independent checks over scripts/test-s02a3.sh evidence (S02A3).

Every Swift target: at least INPUTS inputs and SECONDS seconds under ASan,
no finding. C: shard inputs add up to INPUTS, each shard at least SECONDS,
ASan and UBSan, no finding. Go: each target at least SECONDS and INPUTS
executions, passing. The thresholds come from toolchain.txt, so a dry run
with smaller numbers validates against its own numbers and says so.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GO_TARGETS = ["FuzzFrameGuard", "FuzzDomainPeek", "FuzzParseManifest", "FuzzParseControl", "FuzzReadActivation", "FuzzParse"]


def main():
    evidence = Path(sys.argv[1]); count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S02A3 validation failed: {message}")

    def read(path):
        return path.read_text(errors="replace").strip() if path.exists() else ""

    toolchain = read(evidence / "toolchain.txt")
    numbers = re.search(r"inputs=(\d+) seconds=(\d+) jobs=(\d+) cShards=(\d+)", toolchain)
    require(numbers, "toolchain.txt records the campaign size")
    inputs, seconds, _, shards = (int(x) for x in numbers.groups())
    qualifying = inputs >= 100_000 and seconds >= 300
    require("head: " in toolchain and "Apple Swift" in toolchain and "go version" in toolchain,
            "toolchain.txt records the commit, Swift and Go")
    # Only this task's own, not yet committed files may differ from the commit.
    own = {"scripts/test-s02a3.sh", "scripts/validate_s02a3.py", "docs/tasks/S02A3.md", "docs/tasks/C06A.md",
           "Tests/KoalaFuzzTests/FuzzCampaignTests.swift"}  # the harness's autorelease-pool fix (S02A3)
    status = toolchain.split("status:\n", 1)[1].split("inputs=", 1)[0].splitlines()
    changed = {line[3:] for line in status if line.strip()}
    require(changed <= own, f"the campaign ran on the committed sources: {sorted(changed - own)}")
    require(read(evidence / "corpus-digest.txt").startswith("corpus "), "the corpus digest is recorded")
    require(read(evidence / "inventory.exit") == "0", f"the inventory check passes: {read(evidence / 'inventory.txt')[-300:]}")
    require(read(evidence / "replay.exit") == "0", "the corpus replays under ASan")

    # The oracles still fire through the direct runner.
    selftest = evidence / "selftest"
    def summary(name):
        return json.loads(read(selftest / name / "summary.json") or "{}")
    require(read(selftest / "selftest-crash/exit") not in ("", "0") and (selftest / "selftest-crash/current").exists(),
            "a trap is detected and its input kept")
    require("FUZZ-FINDING hang: selftest-hang" in read(selftest / "selftest-hang/log.txt"), "a hang is detected")
    require(str(summary("selftest-grow").get("finding", "")).startswith("memory"), "memory growth is detected")
    require(str(summary("selftest-fd").get("finding", "")).startswith("descriptors"), "a descriptor leak is detected")
    require("asan runtime: " in toolchain and "libclang_rt.asan" in toolchain, "the ASan runtime is recorded")

    targets = read(evidence / "swift-targets.txt").split()
    inventory = json.loads((ROOT / "fuzz/inventory.json").read_text())
    expected = sorted({e["target"] for e in inventory["entries"] if ":" not in e["target"] and e["target"] != "none"})
    require(targets == expected and len(targets) >= 33, f"every Swift inventory target ran: {len(targets)}")
    slowest = None
    for name in targets:
        directory = evidence / "swift" / name
        summary = json.loads(read(directory / "summary.json") or "{}")
        require(read(directory / "exit") == "0", f"{name}: the campaign passed: {read(directory / 'log.txt')[-400:]}")
        require(summary.get("finding") is None, f"{name}: no finding: {summary.get('finding')}")
        require(summary.get("inputs", 0) >= inputs, f"{name}: {summary.get('inputs')} inputs, want {inputs}")
        require(summary.get("seconds", 0) >= seconds, f"{name}: {summary.get('seconds')} s, want {seconds}")
        require(summary.get("coverageGuided") is False, f"{name}: the limitation is recorded")
        if slowest is None or summary["inputs"] < slowest[1]:
            slowest = (name, summary["inputs"])

    total = 0
    for shard in range(1, shards + 1):
        summary = json.loads(read(evidence / "c" / f"shard-{shard}" / "summary.json") or "{}")
        require(read(evidence / "c" / f"shard-{shard}.exit") == "0", f"C shard {shard} passed")
        require(summary.get("seed") == shard and not summary.get("findings"), f"C shard {shard}: seed and no findings")
        require(summary.get("seconds", 0) >= seconds, f"C shard {shard}: {summary.get('seconds')} s")
        require(set(summary.get("sanitizers", [])) == {"address", "undefined"}, f"C shard {shard}: ASan and UBSan")
        total += summary.get("inputs", 0)
    require(total >= inputs, f"C inputs add up to {total}, want {inputs}")

    for name in GO_TARGETS:
        text = read(evidence / "go" / f"{name}.txt")
        require(read(evidence / "go" / f"{name}.exit") == "0" and "\nPASS" in "\n" + text,
                f"{name} passed: {text[-400:]}")
        execs = [int(x) for x in re.findall(r"execs: (\d+)", text)]
        # Go prints 57s, then 1m0s, 4m59s, 5m0s.
        elapsed = [int(m or 0) * 60 + int(s) for m, s in re.findall(r"elapsed: (?:(\d+)m)?(\d+)s", text)]
        require(execs and execs[-1] >= inputs, f"{name}: {execs[-1] if execs else 0} executions, want {inputs}")
        require(elapsed and elapsed[-1] >= seconds, f"{name}: {elapsed[-1] if elapsed else 0} s, want {seconds}")
    require(read(evidence / "go" / "test-all.exit") == "0", "go test ./... passes")

    kind = "qualification" if qualifying else f"DRY RUN ({inputs} inputs, {seconds} s): not qualification"
    print(f"S02A3 validation passed: {count} checks; {kind}; {len(targets)} Swift targets "
          f"(fewest inputs: {slowest[0]} {slowest[1]}), C {total} inputs in {shards} shards, {len(GO_TARGETS)} Go targets")


if __name__ == "__main__":
    main()
