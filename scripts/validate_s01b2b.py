#!/usr/bin/env python3
"""Independent checks over S01B2B evidence: port publication on the
production path with real lean guests (reachability, collision, inspect,
audit, and release of every bind on each loss path)."""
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
            raise SystemExit(f"S01B2B validation failed: {message}")

    def text(path):
        return path.read_text() if path.exists() else ""

    def exit_of(name):
        return text(cli / f"{name}.exit").strip()

    def probe(name):
        return text(probes / f"{name}.exit").strip()

    def pids(name):
        return text(evidence / name).split()

    def inspect(name):
        return json.loads(text(cli / f"{name}.out"))

    def load(name):
        return json.loads(text(evidence / name))

    fixed = int(text(evidence / "fixed-port.txt"))
    lan = text(evidence / "host-lan.txt").strip()

    # Before any run: nothing attached, nothing published.
    require(exit_of("create-pub") == "0", "the publishing VM is created")
    stopped = inspect("inspect-stopped")["network"]
    require(stopped.get("attached") is False and stopped.get("published") == [],
            f"a stopped VM publishes nothing: {stopped}")

    # AC1 and AC4: the resolved exposure while running.
    require(exit_of("start-1") == "0", "the publishing VM starts")
    running = inspect("inspect-running-1")
    network = running["network"]
    published = network.get("published", [])
    require(network.get("attached") is True and len(published) == 5,
            f"inspect shows the five bound listeners: {network}")
    require(all(entry["hostPort"] > 0 for entry in published), "every port is the actual bound port")
    by = {(e["protocol"], e["hostAddress"], e["scope"]): e for e in published}
    tcp_ports = [e["hostPort"] for e in published if e["protocol"] == "tcp" and e["hostAddress"] == "127.0.0.1"]
    require(fixed in tcp_ports and len(tcp_ports) == 2, f"the fixed loopback port is bound as requested: {tcp_ports}")
    require(("tcp", "::1", "loopback") in by and ("tcp", "0.0.0.0", "lan") in by
            and ("udp", "127.0.0.1", "loopback") in by, f"every requested exposure is present: {sorted(by)}")
    human = text(cli / "inspect-running-1-human.out")
    # W12: the human view's listener lines, as InspectRendererTests pins them.
    require("not listening" not in human and f"127.0.0.1:{fixed} -> 8080/tcp (loopback)" in human
            and "[::1]:" in human and "/tcp (lan)" in human and "/udp (loopback)" in human,
            "the human inspect view lists every listener")

    # AC1: reachability of real guest services.
    reach = load("reach-running-1.json")
    for entry in reach:
        if entry["hostAddress"] == "0.0.0.0" and lan == "none":
            print("note: the host had no LAN address; the wildcard listener was not reached")
            continue
        expected = "udp-ok:ping" if entry["protocol"] == "udp" else "pub-8080"
        require(entry["reply"] == expected,
                f"{entry['protocol']} {entry['hostAddress']}:{entry['hostPort']} reaches the guest: {entry['reply']}")
    require(probe("pub-unlisted-local") == "0", "the unlisted guest service (8081) is running in the guest")
    helper = pids("helpers-running-1.txt")
    require(len(helper) == 1, f"the VM has one helper: {helper}")
    listeners = [line for line in text(evidence / "listeners-running-1.txt").splitlines()
                 if line and "->" not in line]
    listened = sorted(int(line.rsplit(":", 1)[1]) for line in listeners)
    require(listened == sorted(e["hostPort"] for e in published),
            f"the helper listens on exactly the published ports, so 8081 is reachable nowhere: {listeners}")
    # lsof sees every live listener as the helper's, so an empty lsof after
    # a loss is evidence of release, not of lsof's blindness.
    owners = text(evidence / "port-owners-running-1.txt").split("== ")[1:]
    require(len(owners) == 5 and all(f"koala-net {helper[0]} " in block for block in owners),
            f"lsof attributes every published port to the helper while it runs: {owners}")
    manager = text(evidence / "manager-pid.txt").split()
    ps = text(evidence / "helper-ps.txt").splitlines()[1:]
    require(manager and len(ps) == 1 and ps[0].split()[1] == manager[0], f"the helper is the manager's child: {ps}")

    # AC4: publication grants the guest no egress; the sandbox is unchanged.
    for name in ["pub-gateway", "pub-public-dns"]:
        require(probe(name) not in ("0", "", "no-exec"), f"{name} is refused")
    profile = text(evidence / "sandbox-pub.sb")
    require(profile and "network" not in profile, "the worker sandbox has no network allowance")

    # AC2: a fixed-port collision fails start before any worker exists.
    require(exit_of("start-collide") != "0"
            and "NETWORK_UNAVAILABLE" in text(cli / "start-collide.out") + text(cli / "start-collide.err"),
            "the colliding VM fails to start with NETWORK_UNAVAILABLE")
    require(inspect("inspect-collide")["observedState"] == "Failed", "the colliding VM is Failed")
    require(len(pids("workers-after-collide.txt")) == 1, "no worker was launched for the colliding VM")
    require(pids("helpers-after-collide.txt") == helper, "no helper remains for the colliding VM")
    db = sqlite3.connect(f"file:{evidence / 'state-final.sqlite3'}?mode=ro", uri=True)
    refusals = [row[0] for row in db.execute(
        "SELECT termination_evidence FROM runs WHERE termination_evidence LIKE '%\"source\":\"network\"%'")]
    require(len(refusals) == 1 and f"127.0.0.1:{fixed}: bind: address already in use" in refusals[0],
            f"the collision's recorded reason names the held port: {refusals}")
    after = load("reach-after-collide.json")
    require(any(e["hostPort"] == fixed and e["reply"] == "pub-8080" for e in after),
            "the original holder of the fixed port still serves")

    # AC3: every loss path releases every bind.
    for phase in ["stop", "worker", "helper", "manager"]:
        released = load(f"release-{phase}.json")
        require(len(released) == 5, f"{phase}: all five listeners were checked")
        for entry in released:
            require(entry["lsof"] == "" and entry["rebound"] is True,
                    f"{phase}: {entry['protocol']} {entry['hostAddress']}:{entry['hostPort']} is free: {entry}")
    require(pids("helpers-after-stop.txt") == [], "stop ends the helper")
    for phase in ["running-2", "running-3", "running-4"]:
        require(exit_of(f"start-{phase[-1]}") == "0", f"{phase}: the VM restarts")
        require(all(e["reply"] in ("pub-8080", "udp-ok:ping") or (e["hostAddress"] == "0.0.0.0" and lan == "none")
                    for e in load(f"reach-{phase}.json")), f"{phase}: the listeners serve again")
    require(inspect("inspect-after-worker")["observedState"] == "Failed", "worker SIGKILL fails the VM")
    require(pids("helpers-after-worker.txt") == [], "worker loss ends the helper")
    degraded = inspect("inspect-after-helper")
    require(degraded["observedState"] == "Degraded" and degraded["network"]["attached"] is False
            and degraded["network"]["published"] == [], f"helper loss: Degraded, nothing published: {degraded['network']}")
    require(", not listening" in text(cli / "inspect-after-helper-human.out"), "the human view shows the detachment")
    require(pids("helpers-after-manager-kill.txt") == [], "manager SIGKILL ends the helper (lifecycle EOF)")
    # Since C09F1 the restarted manager rebuilds the session of a VM that
    # kept running: a new helper, the same five listeners, serving again.
    recovered = inspect("inspect-after-manager")
    require(recovered["observedState"] == "Running" and recovered["network"]["attached"] is True
            and len(recovered["network"]["published"]) == 5,
            f"after the manager's restart the VM keeps Running with its network rebuilt: {recovered['network']}")
    rebuilt = pids("helpers-after-recovery.txt")
    require(len(rebuilt) == 1 and rebuilt != pids("helpers-running-4.txt"), f"a new helper serves the rebuilt session: {rebuilt}")
    require(all(e["reply"] in ("pub-8080", "udp-ok:ping") or (e["hostAddress"] == "0.0.0.0" and lan == "none")
                for e in load("reach-after-manager.json")), "after recovery the listeners serve again")
    stopped = inspect("inspect-stopped-1")["network"]
    require(stopped["attached"] is False and stopped["published"] == [], "a stopped VM publishes nothing")

    # AC4: audit.
    rows = {run: digest for run, digest in db.execute("SELECT run_id, policy_digest FROM run_networks")}
    require(len(rows) == 4, f"four sessions were recorded: {len(rows)}")
    events = [json.loads(line[5:]) for line in text(evidence / "events.raw").splitlines() if line.startswith("data:")]
    attached = [e for e in events if e.get("kind") == "network.attached"]
    # Four starts, and phase 4's rebuild after the manager's restart (C09F1),
    # which records the run's new digest; each run's latest one is its record's.
    latest = {e.get("runId"): e for e in attached}
    require(len(attached) == 5 and len(latest) == 4 and all(e.get("count") == 5 for e in attached)
            and all(rows.get(run) == e.get("grantDigest") for run, e in latest.items()),
            f"each activation and the rebuild are audited with the policy digest and listener count: {attached}")
    collide = text(evidence / "collide-id.txt").strip()
    require(not any(e.get("vmId") == collide for e in attached), "the refused activation is not audited as attached")
    # Helper loss degrades phase 3's run; manager loss is now a rebuild
    # (C09F1), audited above as phase 4's second attachment.
    lost = [e for e in events if e.get("kind") == "vm.degraded"]
    runs = list(dict.fromkeys(e.get("runId") for e in attached))
    require(len(lost) == 1 and lost[0].get("errorCode") == "NETWORK_HELPER_LOST" and len(runs) == 4
            and lost[0].get("runId") == runs[2], f"helper loss is audited on its run: {lost}")

    require(pids("helpers-final.txt") == [] and pids("workers-final.txt") == [], "no helper or worker remains")
    print(f"S01B2B validation passed: {count} checks")


if __name__ == "__main__":
    main()
