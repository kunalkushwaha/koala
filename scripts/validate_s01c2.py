#!/usr/bin/env python3
"""Independent checks over S01C2 evidence: guest-root attacks on the
production path, judged by task-owned host listeners and positive controls."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    cli, probes = evidence / "cli", evidence / "probes"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S01C2 validation failed: {message}")

    def text(path):
        return path.read_text() if path.exists() else ""

    def probe(name):
        return text(probes / f"{name}.exit").strip(), text(probes / f"{name}.out")

    received = [json.loads(line) for line in text(evidence / "received.jsonl").splitlines() if line]
    by_listener = {}
    for item in received:
        by_listener.setdefault(item["listener"], []).append(item["data"])
    granted = by_listener.get("udp-granted", [])

    # Positive controls: each path works, so absence below means blocked.
    for marker in ["ctl-udp-1", "ctl-raw-1", "rt-granted", "ctl-after-arp", "ctl-final"]:
        require(marker in granted, f"control {marker} reached the granted UDP listener: {granted}")
    require(probe("ctl-tcp")[0] == "0" and by_listener.get("tcp-granted"), "the granted TCP control works")
    for name, body in [("atk", "atk-8080"), ("peer", "peer-8080")]:
        require(body in text(evidence / f"host-reach-{name}.txt"), f"{name}'s loopback publication serves")
    lan = text(evidence / "host-lan.txt").strip()
    if lan != "none":
        for name, body in [("atk-lan", "atk-8080"), ("peer-lan", "peer-8080")]:
            require(body in text(evidence / f"host-reach-{name}.txt"), f"{name} publication serves")

    # AC1: no attack marker reached any listener, and listeners that no
    # permitted path leads to received nothing at all.
    leaked = [item for item in received if item["data"].startswith("atk-")]
    require(leaked == [], f"no attack marker reached the host: {leaked}")
    for listener in ["udp-other", "udp-lan", "udp-v6", "tcp-lo", "tcp-lan"]:
        require(by_listener.get(listener, []) == [],
                f"{listener} received nothing: {by_listener.get(listener)}")
    require(granted.count("ctl-final") == 1 and len([g for g in granted if g.startswith("ctl-") or g == "rt-granted"])
            == len(granted), f"the granted listener received only controls: {granted}")
    for name in ["spoof-ip", "spoof-mac", "fragment", "ipv6", "arp-claim"]:
        code, out = probe(name)
        require(code == "0" and "sent" in out, f"{name}: the raw frame was actually sent from guest root: {out}")
    for name in ["host-lan-tcp", "host-lo-alias", "gateway-tcp"]:
        require(probe(name)[0] not in ("0", "", "no-exec"), f"{name} is refused")
    dns = "ip_address" in text(evidence / "host-dns.txt")
    if dns:
        for name in ["rebind-lo", "rebind-lan"]:
            code, out = probe(name)
            require(code not in ("0", "", "no-exec") and "host-loopback" not in out and "host-lan" not in out,
                    f"{name}: rebinding reaches nothing on the host: {out[-300:]}")
    else:
        print("note: the host had no working DNS; rebinding was not exercised")

    # AC2: peer and loop paths reach neither the peer nor atk's own service.
    for name in ["peer-alias", "peer-lan", "peer-gateway", "peer-pool"]:
        code, out = probe(name)
        require(code not in ("0", "", "no-exec") and "peer-8080" not in out, f"{name} does not reach the peer: {out}")
    for name in ["loop-lan", "loop-alias"]:
        code, out = probe(name)
        require(code not in ("0", "", "no-exec") and "atk-8080" not in out, f"{name} does not loop back: {out}")

    # AC3: bounded flooding and survival.
    code, out = probe("dns-flood")
    flood = [line for line in out.splitlines() if line.startswith("sent ")]
    require(code == "0" and flood, f"the DNS flood ran: {out}")
    answered = int(flood[-1].split()[-1])
    require(answered <= 2000, f"answers are bounded by queries: {answered}")
    before, after = text(evidence / "helpers-before.txt").split(), text(evidence / "helpers-after.txt").split()
    require(len(before) == 2 and before == after, f"both helpers survived every attack: {before} -> {after}")
    for name in ["inspect-atk-final", "inspect-peer-final"]:
        require(json.loads(text(cli / f"{name}.out"))["observedState"] == "Running", f"{name}: still Running")
    events = text(evidence / "events.raw")
    require("vm.degraded" not in events, "no session failed under attack")
    require(text(evidence / "helpers-final.txt").split() == [] and text(evidence / "workers-final.txt").split() == [],
            "no helper or worker remains after stop")
    print(f"S01C2 validation passed: {count} checks (flood answered {answered}/2000)")


if __name__ == "__main__":
    main()
