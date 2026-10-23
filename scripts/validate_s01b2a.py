#!/usr/bin/env python3
"""Independent checks over S01B2A evidence: production network sessions on
real lean guests (configuration, egress, loss handling, refusals)."""
import json
import sqlite3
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
            raise SystemExit(f"S01B2A validation failed: {message}")

    def text(path):
        return path.read_text() if path.exists() else ""

    def exit_of(name):
        return text(cli / f"{name}.exit").strip()

    def probe(name):
        return text(probes / f"{name}.exit").strip()

    def pids(name):
        return text(evidence / name).split()

    def state(name):
        return json.loads(text(cli / f"{name}.out"))["observedState"]

    # Sessions: one helper per VM, children of the manager.
    require(exit_of("start-grant") == "0" and exit_of("start-internet") == "0", "both VMs started")
    require(len(pids("helpers-grant.txt")) == 1 and len(pids("helpers-both.txt")) == 2,
            "each VM has its own helper process")
    manager = text(evidence / "manager-pid.txt").split()
    ps = text(evidence / "helper-ps.txt").splitlines()[1:]
    require(manager and len(ps) == 2 and all(line.split()[1] == manager[0] for line in ps),
            f"both helpers are the manager's children: {ps}")

    # AC1: guest configuration.
    require(probe("grant-config") == "0", "the guest has 192.168.127.2/24, gateway .1 and DNS .1")
    require(probe("internet-config") == "0", "the internet VM's NIC is configured")

    # AC2: egress per spec.
    require(probe("grant-alias-dns") == "0", "the host-service alias resolves through the helper")
    require(probe("grant-granted") == "0", "the granted host service is reachable")
    for name in ["grant-other-port", "grant-gateway", "grant-public-dns"]:
        require(probe(name) not in ("0", "", "no-exec"), f"{name} is refused")
    lan = text(evidence / "host-lan.txt").strip()
    if lan != "none":
        require(probe("grant-host-lan") not in ("0", "", "no-exec"), "the host's LAN address is refused (no grant)")
        require(probe("internet-host-lan") not in ("0", "", "no-exec"),
                "internet on does not reach the host's own address")
    require(probe("internet-alias") not in ("0", "", "no-exec"), "no alias exists without a grant")
    host_dns = "ip_address" in text(evidence / "host-dns.txt")
    if host_dns:
        require(probe("internet-dns") == "0", "internet on resolves public names")
        require(probe("internet-http") == "0", "internet on reaches a public HTTP service")
    else:
        print("note: the host had no working DNS; internet reachability was not exercised")

    # AC4: no network allowance in the worker sandbox; the packet descriptor.
    for vm in ["net-grant", "net-internet"]:
        profile = text(evidence / f"sandbox-{vm}.sb")
        require(profile and "network" not in profile, f"{vm}'s worker sandbox has no network allowance")
        bootstrap = json.loads(text(evidence / f"bootstrap-{vm}.json"))
        require(bootstrap["descriptors"].get("network-packet") == 12, f"{vm} inherits network-packet at 12")

    # AC3: helper loss.
    grant_helper, internet_helper = text(evidence / "helper-pids.txt").split()
    require(state("inspect-grant-after-helper") == "Degraded", "helper SIGKILL marks the VM Degraded")
    require(probe("grant-after-helper") not in ("0", "", "no-exec"), "no traffic flows after helper loss")
    require(grant_helper not in pids("helpers-after-helper-kill.txt"), "the killed helper is gone")
    require(exit_of("stop-grant") == "0", "a Degraded VM stops")
    # Worker loss.
    require(state("inspect-internet-after-worker") == "Failed", "worker SIGKILL fails the VM")
    require(internet_helper not in pids("helpers-after-worker-kill.txt"), "worker loss closes the session")
    # Manager loss.
    require(len(pids("helpers-before-manager-kill.txt")) == 1, "the restarted grant VM has a helper")
    require(pids("helpers-after-manager-kill.txt") == [], "manager SIGKILL ends every helper (lifecycle EOF)")
    # Since C09F1 a restarted manager rebuilds the run's network (S01B2A1):
    # the VM stays Running and attached; only the helper loss degrades it.
    after_manager = json.loads(text(cli / "inspect-grant-after-manager.out"))
    require(after_manager["observedState"] == "Running" and after_manager["network"]["attached"] is True,
            f"after the manager loss the network is rebuilt: {after_manager['observedState']}")
    require(exit_of("stop-grant-2") == "0", "it stops afterwards")
    events = [json.loads(line[5:]) for line in text(evidence / "events-with-helper.raw").splitlines()
              if line.startswith("data:")]
    degraded = [e for e in events if e.get("kind") == "vm.degraded"]
    attached = {}
    for e in events:
        if e.get("kind") == "network.attached":
            attached[e.get("runId")] = attached.get(e.get("runId"), 0) + 1
    rebuilt = [run for run, n in attached.items() if n >= 2 and run not in {e.get("runId") for e in degraded}]
    require(len(degraded) == 1 and degraded[0].get("errorCode") == "NETWORK_HELPER_LOST" and len(rebuilt) == 1,
            f"the helper loss is audited as vm.degraded NETWORK_HELPER_LOST, the manager loss as a rebuild: {degraded} {attached}")

    # AC4: refusals before any worker.
    require(exit_of("start-bad") != "0" and "NETWORK_POLICY_INVALID" in text(cli / "start-bad.err") + text(cli / "start-bad.out"),
            "a spec that does not compile fails with NETWORK_POLICY_INVALID")
    require(state("inspect-bad") == "Failed", "the refused VM is Failed")
    require(pids("workers-after-bad.txt") == [], "no worker was launched for it")
    require(exit_of("start-grant-nohelper") != "0"
            and "NETWORK_UNAVAILABLE" in text(cli / "start-grant-nohelper.err") + text(cli / "start-grant-nohelper.out"),
            "without a helper, a granted spec is refused with NETWORK_UNAVAILABLE")
    require(exit_of("start-plain") == "0", "without a helper, an internet-only VM still boots")
    require(probe("plain-no-nic") not in ("0", "", "no-exec"), "and it has no NIC")
    require(pids("helpers-nohelper.txt") == [], "no helper runs without configuration")

    # Final inventory.
    require(pids("helpers-final.txt") == [] and pids("workers-final.txt") == [], "no helper or worker remains")
    db = sqlite3.connect(f"file:{evidence / 'state-final.sqlite3'}?mode=ro", uri=True)
    rows = db.execute("SELECT count(*), sum(policy_digest GLOB 'sha256:*') FROM run_networks").fetchone()
    require(rows[0] == 3 and rows[1] == 3, f"three sessions were recorded with digests: {rows}")
    refusals = [row[0] for row in db.execute(
        "SELECT termination_evidence FROM runs WHERE termination_evidence LIKE '%\"source\":\"network\"%'")]
    require(any("/network/allow/0" in (e or "") for e in refusals),
            f"the compile refusal's pointer is recorded with the run: {refusals}")
    print(f"S01B2A validation passed: {count} checks")


if __name__ == "__main__":
    main()
