#!/usr/bin/env python3
import json
import re
import pathlib
import sys


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


evidence = pathlib.Path(sys.argv[1]).resolve()
root = pathlib.Path(sys.argv[2]).resolve()
package = (root / "Package.swift").read_text()
resolved = json.loads((root / "Package.resolved").read_text())
server = (root / "Sources/KoalaAPI/LocalAPIServer.swift").read_text()
contract = (root / "docs/contracts/execution-stream-websocket.md").read_text()
openapi = json.loads((root / "docs/contracts/openapi.json").read_text())

require('exact: "2.103.0"' in package, "SwiftNIO must be directly and exactly pinned")
pin = next(
    (pin for pin in resolved["pins"] if pin["identity"] == "swift-nio"), None
)
require(pin is not None, "swift-nio lock entry is missing")
require(pin["state"]["version"] == "2.103.0", "swift-nio lock version changed")
require(
    pin["state"]["revision"] == "21de5f08c1a166a6dd293d0e587ad977bf8dac5d",
    "swift-nio lock revision changed",
)
require("bind(unixDomainSocketPath:" in server, "API listener is not Unix-only")
require("getpeereid" in server, "accepted-peer credential check is missing")
require("maximumActiveConnections" in server, "connection admission bound is missing")
require("force: true" in server, "slow-writer forced close is missing")
require("WorkerStreamConnecting" in (root / "Sources/KoalaManager/WorkerStreamClient.swift").read_text(),
        "manager/worker stream bridge is missing")

operation = openapi["paths"]["/v1/executions/{id}/attach"]["get"]
require("101" in operation["responses"], "OpenAPI lacks the upgrade response")
query = {item["name"]: item for item in operation["parameters"]}
require(query["runId"]["required"] and query["write"]["required"],
        "OpenAPI attach identity/write query is incomplete")
require("cursor" in query, "OpenAPI attach cursor is missing")
for phrase in ("65,536", "five seconds", "Disconnect", "1002", "1007", "1009"):
    require(phrase in contract, f"public stream contract is missing {phrase!r}")

wire = (evidence / "websocket-wire-tests.txt").read_text()
bridge = (evidence / "worker-bridge-tests.txt").read_text()
full = (evidence / "full-swift-test.txt").read_text()
release = (evidence / "release-build.txt").read_text()
# At least the 8 W02B wire tests; later tasks add transport tests to the suite.
wire_run = re.search(r"Test run with (\d+) tests .* passed", wire)
require(wire_run is not None and int(wire_run.group(1)) >= 8, "raw WebSocket suite did not pass")
require("2 tests" in bridge and "passed" in bridge, "worker bridge suite did not pass")
require("Test run with" in full and "passed" in full, "full Swift suite did not pass")
require(
    "Build complete!" in release or "Build of target: 'KoalaExecution' complete!" in release,
    "optimized KoalaExecution build did not pass",
)

result = {
    "schemaVersion": 1,
    "status": "ok",
    "checks": 19,
    "swiftNIOVersion": pin["state"]["version"],
    "swiftNIORevision": pin["state"]["revision"],
}
(evidence / "validation.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
print(json.dumps(result, sort_keys=True))
