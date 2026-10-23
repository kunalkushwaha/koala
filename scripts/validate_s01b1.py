#!/usr/bin/env python3
"""Independent checks over S01B1 evidence: real-helper publication through the
Swift provider, release on close, all-or-nothing collision, and the Go
real-socket/guest-stack tests."""
import json
import re
import sys
from pathlib import Path

REQUIRED_GO_TESTS = [
    "TestPublishedTCPReachesOnlyTheDeclaredGuestPortWithHalfClose",
    # S01B1A: S01E (e0b02dc) split the UDP test in two.
    "TestPublishedUDPMapsEachClient",
    "TestPublishedUDPExpiresIdleMappings",
    "TestInboundFlowsShareTheSessionQuota",
    "TestGuestCannotHijackOrExtendInboundFlows",
    "TestBindsAreAllOrNothing",
    "TestPublicationNeverSharesAPortWithAnExistingListener",
    "TestIPv6LoopbackStaysIPv6LoopbackOnly",
    "TestSessionCloseReleasesEveryListener",
    "TestHelperProcessOwnsListenersAndKillReleasesThem",
    "TestHelperCollisionFailsBeforeReady",
    "TestActivationRevalidatesPublication",
    "TestTransientListenerErrorsDoNotStopServing",
]


def main():
    evidence = Path(sys.argv[1])
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S01B1 validation failed: {message}")

    go = (evidence / "go-test.txt").read_text()
    require("FAIL" not in go, "no Go test failed")
    for name in REQUIRED_GO_TESTS:
        require(re.search(rf"^--- PASS: {name} ", go, re.M), f"{name} ran and passed")

    report = json.loads((evidence / "published.json").read_text())
    ports = report["published"]
    require([(p["protocol"], p["scope"], p["hostAddress"], p["guestPort"]) for p in ports] ==
            [("tcp", "loopback", "127.0.0.1", 80), ("udp", "loopback", "127.0.0.1", 53),
             ("tcp", "loopback", "::1", 8080)], f"the provider reports the requested listeners: {ports}")
    require(all(1 <= p["hostPort"] <= 65535 for p in ports), "kernel-chosen ports are actual ports")
    lsof = report["lsofWhileActive"]
    for p in ports:
        proto = p["protocol"].upper()
        host = "[::1]" if p["hostAddress"] == "::1" else p["hostAddress"]
        require(re.search(rf"{proto} {re.escape(host)}:{p['hostPort']}\b", lsof),
                f"lsof shows helper {report['helperPID']} bound to {proto} {host}:{p['hostPort']}")
    require("LISTEN" in lsof, "the TCP listeners are listening")
    require(report["lsofAfterClose"].strip() == "", "the helper holds no socket after close")
    rebind = json.loads((evidence / "rebind.json").read_text())
    require(all(entry["rebound"] is True for entry in rebind), f"every port is free again: {rebind}")

    collision = report["collision"]
    require(collision["error"] != "", "a held port fails activation")
    require("address already in use" in collision["error"],
            f"the activation error names the bind failure (S01B2B): {collision['error']}")
    logs = "".join(p.read_text() for p in (evidence / "helper-diagnostics").glob("*.stderr.log"))
    require(f"127.0.0.1:{collision['heldPort']}: bind: address already in use" in logs,
            f"the helper names the held port: {logs!r}")
    require(collision["phase"] in ("failed", "unobservable") and collision["published"] == [],
            "the failed session reports no listeners")
    stderr = (evidence / "published.stderr").read_text()
    require("koala-network-fixture:" not in stderr, "the fixture completed")
    require(any(e["label"] == "collision-free" and e["rebound"] is True for e in rebind if "label" in e),
            "the free entry of the failed activation was rolled back")

    compiled = json.loads((evidence / "compiled.json").read_text())
    require(all(c["helperPhase"] == "active" for c in compiled["cases"]),
            "S01A2 compiled activations still activate the real helper")
    print(f"S01B1 validation passed: {count} checks")


if __name__ == "__main__":
    main()
