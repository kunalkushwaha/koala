#!/usr/bin/env python3
import hashlib
import json
import pathlib
import re
import sys


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


evidence = pathlib.Path(sys.argv[1]).resolve()
root = pathlib.Path(sys.argv[2]).resolve()
report = json.loads((evidence / "hardware" / "report.json").read_text())
profiles = {item["profile"]: item for item in report["profiles"]}
require(set(profiles) == {"lean", "full"}, "both real guest profiles are required")
zero_digest = hashlib.sha256(bytes(2_359_296)).hexdigest()
checks = 0
for name, item in profiles.items():
    require(item["pipeStdoutBytes"] == 2_359_296, f"{name}: stdout byte count")
    require(item["pipeStderrBytes"] == 2_359_296, f"{name}: stderr byte count")
    require(item["pipeStdoutSHA256"] == zero_digest, f"{name}: stdout checksum")
    require(item["pipeStderrSHA256"] == zero_digest, f"{name}: stderr checksum")
    require(item["outputBeforeResult"], f"{name}: result preceded output")
    require(item["writerContentionRejected"], f"{name}: second writer accepted")
    require(item["slowFollowerDidNotBlock"], f"{name}: slow follower blocked process")
    require(item["reconnectGapFrom"] == 1, f"{name}: gap start")
    require(
        item["reconnectFirstSequence"] == item["reconnectGapThrough"] + 1,
        f"{name}: gap boundary",
    )
    require(item["managerRelaunchReattached"], f"{name}: manager relaunch")
    require(item["eofObserved"], f"{name}: stdin EOF")
    require(item["ptySizeObserved"], f"{name}: PTY resize")
    require(item["ptyInputObserved"], f"{name}: PTY input")
    require(item["ptyDetachSurvived"], f"{name}: PTY detach")
    require(item["ptySignal"] == 15, f"{name}: signal result")
    require(item["terminationConfirmed"], f"{name}: teardown")
    journal_path = pathlib.Path(item["journal"])
    require(journal_path.is_file(), f"{name}: journal missing")
    records = [json.loads(line) for line in journal_path.read_text().splitlines()]
    require(
        sum(record.get("kind") == "execution-result" for record in records) >= 3,
        f"{name}: durable results missing",
    )
    checks += 17

worker_tests = (evidence / "worker-tests.txt").read_text()
release = (evidence / "release-build.txt").read_text()
test_count = re.search(r"Test run with (\d+) tests .* passed", worker_tests)
require(test_count is not None and int(test_count.group(1)) >= 35, "worker tests failed")
require(
    "Build complete!" in release or "Build of product" in release and "complete!" in release,
    "optimized fixture build failed",
)
require("client-v3" in (root / "Experiments/F08/Guest/koala-host-exec.c").read_text(),
        "broker v3 missing")
# Since 173cfa5 the full adapter enters /host and runs the wrapper directly;
# broker v3 remains only for readiness, shutdown and the feasibility transcript.
protocol = (root / "docs/guest-protocol.md").read_text()
require("`/host`" in protocol and "invokes the same wrapper directly" in protocol,
        "full execution adapter contract missing")
checks += 4

result = {"schemaVersion": 1, "status": "ok", "checks": checks, "profiles": sorted(profiles)}
(evidence / "validation.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
print(json.dumps(result, sort_keys=True))
