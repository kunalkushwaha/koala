#!/usr/bin/env python3
"""L08C3: S01C1's checks on Linux. The same checks as validate_s01c1.py,
except that the kernel table is read with `ip -4 route show table all` and
`ip -o -4 addr show` instead of macOS's `netstat -rn -f inet` and `ifconfig`
(a recorded difference): the route scan matches the live kernel table,
real-helper sessions move through route revisions fail-closed, and the Go
session test passed."""
import ipaddress
import json
import re
import sys
from pathlib import Path

def ip_routes(text):
    """(prefix, netif) for unicast routes outside the `local` table, from
    `ip -4 route show table all`: the routes the Linux scanner counts."""
    result = set()
    for line in text.splitlines():
        parts = line.split()
        if not parts or parts[0] in ("local", "broadcast", "multicast", "unreachable", "blackhole",
                                     "prohibit", "throw", "anycast", "nat"):
            continue
        if "table" in parts and parts[parts.index("table") + 1] == "local":
            continue
        if "dev" not in parts:
            continue
        destination = parts[0]
        prefix = "0.0.0.0/0" if destination == "default" else str(ipaddress.ip_network(
            destination if "/" in destination else destination + "/32", strict=False))
        result.add((prefix, parts[parts.index("dev") + 1]))
    return result


def ip_addresses(text):
    """IPv4 interface addresses, from `ip -o -4 addr show`."""
    return {m.group(1) for m in re.finditer(r"\binet (\d+\.\d+\.\d+\.\d+)/", text)}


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
    # The Linux scanner flags the routes it counts (HostRouteClassifier.linuxUsableRoute).
    scanned = {(f"{r['destination']}/{r['prefixLength']}", r["interface"]) for r in snapshot["routes"]
               if r["flags"] & 1}
    before, after = ip_routes(text("ip-route-before.txt")), ip_routes(text("ip-route-after.txt"))
    require(len(scanned) > 0, "the scan read routes")
    require(before & after <= scanned, f"every stable kernel route is scanned: missing {sorted((before & after) - scanned)}")
    require(scanned <= before | after, f"the scan invents no route: extra {sorted(scanned - (before | after))}")
    addresses = ip_addresses(text("ip-addr-before.txt")) & ip_addresses(text("ip-addr-after.txt"))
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
