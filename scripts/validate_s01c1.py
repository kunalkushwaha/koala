#!/usr/bin/env python3
"""Independent checks over S01C1 evidence: the route scan matches the live
kernel table (netstat/ifconfig), real-helper sessions move through route
revisions fail-closed, and the Go session test passed."""
import ipaddress
import json
import re
import sys
from pathlib import Path

RTF_LLINFO, RTF_WASCLONED = 0x400, 0x20000


def netstat_routes(text):
    """(prefix, netif) for stable entries: not cloned (W) and not link-layer (L)."""
    result = set()
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 4 or parts[0] in ("Routing", "Internet:", "Destination"):
            continue
        destination, flags, netif = parts[0], parts[2], parts[3]
        if "W" in flags or "L" in flags:
            continue
        if destination == "default":
            prefix = "0.0.0.0/0"
        elif "/" in destination:
            address, length = destination.split("/")
            octets = address.split(".") + ["0"] * (4 - len(address.split(".")))
            prefix = str(ipaddress.ip_network(".".join(octets[:4]) + "/" + length, strict=False))
        else:
            octets = destination.split(".")
            length = 32 if "H" in flags else 8 * len(octets)
            prefix = str(ipaddress.ip_network(".".join(octets + ["0"] * (4 - len(octets))) + f"/{length}",
                                              strict=False))
        result.add((prefix, netif))
    return result


def ifconfig_addresses(text):
    return {m.group(1) for m in re.finditer(r"^\s+inet (\d+\.\d+\.\d+\.\d+) ", text, re.M)}


def main():
    evidence = Path(sys.argv[1])
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S01C1 validation failed: {message}")

    text = lambda name: (evidence / name).read_text()
    snapshot = json.loads(text("routes-snapshot.json"))

    # AC1: the scan is complete against the kernel table.
    scanned = {(f"{r['destination']}/{r['prefixLength']}", r["interface"]) for r in snapshot["routes"]
               if not r["flags"] & (RTF_LLINFO | RTF_WASCLONED)}
    before, after = netstat_routes(text("netstat-before.txt")), netstat_routes(text("netstat-after.txt"))
    require(len(scanned) > 0, "the scan read routes")
    require(before & after <= scanned, f"every stable kernel route is scanned: missing {sorted((before & after) - scanned)}")
    require(scanned <= before | after, f"the scan invents no route: extra {sorted(scanned - (before | after))}")
    addresses = ifconfig_addresses(text("ifconfig-before.txt")) & ifconfig_addresses(text("ifconfig-after.txt"))
    hosts = {p.split("/")[0] for p in snapshot["hostPrefixes"]}
    require(hosts == {a for a in addresses if not a.startswith("127.") and not a.startswith("169.254.")},
            f"host prefixes are exactly the interface addresses: {sorted(hosts)} vs {sorted(addresses)}")
    prohibited = {ipaddress.ip_network(p) for p in snapshot["prohibitedPrefixes"]}
    for prefix, netif in before & after:
        network = ipaddress.ip_network(prefix)
        if network.prefixlen == 0 or network.is_loopback or network.is_link_local or network.is_multicast \
                or network.network_address == ipaddress.ip_address("255.255.255.255"):
            continue
        if network.prefixlen == 32 and str(network.network_address) in hosts:
            continue
        require(network in prohibited, f"routed network {prefix} via {netif} is prohibited")
    require(snapshot["protectedPrefixes"] == ["192.168.127.0/24"], "the Koala pool is protected")
    require(not any(p.startswith("0.0.0.0/0") or p.startswith("127.") for p in snapshot["prohibitedPrefixes"]),
            "default and loopback are never route-prohibited")

    # AC1/AC3 with real helpers.
    routes = json.loads(text("routes.json"))
    steps = {s["step"]: s for s in routes["steps"]}
    for name, revision, phase in [("activated", 1, "active"), ("revision-2", 2, "active"),
                                  ("uncertain", 2, "suspended"), ("revision-3", 3, "active")]:
        for run in ["a", "b"]:
            helper = steps[name][run]
            require(helper["phase"] == phase and helper["routeRevision"] == revision and helper["helperAlive"],
                    f"{name}: helper {run} acknowledged {phase} at revision {revision}: {helper}")
    require(routes["vpnPrefixPresent"], "revision 2 carried the new VPN prefix")
    final = steps["revision-4"]
    require(final["a"]["phase"] == "failed" and not final["a"]["helperAlive"] and final["a"]["routeRevision"] == 3,
            f"the killed helper's session failed and never resumed: {final['a']}")
    require(final["b"]["phase"] == "active" and final["b"]["routeRevision"] == 4,
            f"the unrelated session resumed independently: {final['b']}")
    require(routes["failedRuns"] == ["run-a"], f"only the killed session is reported failed: {routes['failedRuns']}")
    require(routes["killedAlive"] is False, "the killed helper is gone")
    require(text("helpers-after.txt").split() == [], "no helper remains after close")

    # AC2 at the session level (Go): reclassification on the real session path.
    go = text("go-route-tests-summary.txt")
    for test in ["TestRouteTransitionsReclassifyEgressFailClosed", "TestRouteUncertaintyAndRevision",
                 "TestResumeFailsClosedWhenARouteChangeInvalidatesAGrant"]:
        require(f"--- PASS: {test}" in go, f"{test} passed")
    require("FAIL" not in go, "no Go route test failed")
    print(f"S01C1 validation passed: {count} checks")


if __name__ == "__main__":
    main()
