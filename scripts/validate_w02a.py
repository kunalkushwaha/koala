#!/usr/bin/env python3
import hashlib
import json
import pathlib
import re
import sys


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(f"W02A validation failed: {message}")


def main() -> None:
    require(len(sys.argv) == 3, "usage: validate_w02a.py EVIDENCE ROOT")
    evidence = pathlib.Path(sys.argv[1])
    root = pathlib.Path(sys.argv[2])
    record = json.loads((evidence / "fixture.json").read_text())
    expected = {
        "schemaVersion": 1,
        "frameLimitBytes": 65536,
        "retentionLimitBytes": 4194304,
        "generatedFrames": 2,
        "maximumGeneratedFrameBytes": 65536,
        "gapFrom": 1,
        "gapThrough": 1,
        "retainedBytes": 6,
        "retainedFrames": 2,
        "outputBeforeTerminal": True,
        "detachedWriterReleased": True,
        "inputCalls": 1,
        "inputSHA256": hashlib.sha256(b"input-once").hexdigest(),
        "eofCalls": 1,
        "resizeCalls": 1,
        "signalCalls": 1,
        "malformedFrameRejected": True,
        "replayRejected": True,
    }
    for key, value in expected.items():
        require(record.get(key) == value, f"fixture {key}")

    focused = (evidence / "stream-tests.txt").read_text(errors="replace")
    worker = (evidence / "worker-tests.txt").read_text(errors="replace")
    runtime = (evidence / "runtime-tests.txt").read_text(errors="replace")
    full = (evidence / "full-swift-test.txt").read_text(errors="replace")
    for name, content in [
        ("focused", focused), ("worker", worker),
        ("runtime", runtime), ("full", full),
    ]:
        require("failed after" not in content, f"{name} test failure")
        require("Test run with" in content and "passed after" in content,
                f"{name} completion")
    focused_count = re.search(r"Test run with (\d+) tests .* passed", focused)
    require(focused_count is not None and int(focused_count.group(1)) >= 8,
            "at least eight focused stream tests")

    source = (root / "Sources/KoalaWorker/ExecutionStream.swift").read_text()
    server = (root / "Sources/KoalaWorker/WorkerStreamServer.swift").read_text()
    runtime_source = (root / "Sources/KoalaRuntime/ProductionWorkerRuntime.swift").read_text()
    contract = (root / "docs/contracts/worker-stream.md").read_text()
    require("retentionBytes: Int = 4 << 20" in source, "4 MiB ring bound")
    require("maximumFrameBytes: Int = 64 << 10" in source, "64 KiB frame bound")
    require("stream-attach" in server and "WorkerStreamServer" in server,
            "authenticated stream server")
    require('"stream-listener": 10' in runtime_source, "inherited descriptor 10")
    require("Worker execution stream protocol v1" in contract, "frozen contract")
    print("W02A evidence validation: PASS")


if __name__ == "__main__":
    main()
