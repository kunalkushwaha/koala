#!/usr/bin/env python3
import json
import plistlib
import sqlite3
import sys
from pathlib import Path


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_c09c.py EVIDENCE REPOSITORY")
    evidence, repository = Path(sys.argv[1]), Path(sys.argv[2])
    checks: list[str] = []

    def require(value: bool, label: str) -> None:
        if not value:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    def load(name: str):
        return json.loads((evidence / name).read_text())

    initial = load("a-initial-status.json")
    cli = load("a-cli-status.json")
    after_cli = load("a-post-cli-status.json")
    crashed = load("a-after-manager-crash-status.json")
    reattached = load("a-reattached-status.json")
    identity = lambda value: (
        value["process"]["runID"], value["process"]["workerInstanceID"],
        value["process"]["pid"], value["process"]["processStartIdentity"])
    require(all(identity(value) == identity(initial)
                for value in [cli, after_cli, crashed, reattached]),
            "CLI exit and manager replacement preserve exact worker identity")
    require(all(value["response"]["phase"] == "ready"
                for value in [initial, cli, after_cli, crashed, reattached]),
            "authenticated control reports ready across manager crash")
    require(load("a-initial-lease.json")["available"] is False and
            load("a-after-manager-crash-lease.json")["available"] is False and
            load("a-explicit-stop-lease.json")["available"] is True,
            "runtime lease stays held until confirmed stop")

    initial_report = load("manager-a-initial-report.json")
    replacement = load("manager-a-replacement-report.json")
    require(initial_report["started"] is True and replacement["started"] is False,
            "one-time authorization is consumed and replacement does not launch")
    require(replacement["state"] == "Running" and
            any(item["state"] == "Running" for item in replacement["recovered"]),
            "replacement manager recovers running worker")

    stopped_vms, stopped_runs = load("a-stopped-vms.json"), load("a-stopped-runs.json")
    stopped_reservations, stopped_leases = (
        load("a-stopped-reservations.json"), load("a-stopped-leases.json"))
    require(stopped_vms == [{"id": "vm-c09c", "observed_state": "Stopped"}],
            "graceful launchd bootout records Stopped")
    require(len(stopped_runs) == 1 and stopped_runs[0]["termination_confirmed_at"] and
            stopped_runs[0]["termination_evidence"],
            "graceful stop has canonical termination evidence")
    require(stopped_reservations[0]["live_bytes"] == 0 and
            stopped_leases[0]["released_at"],
            "graceful stop releases durable reservations and disk lease")

    b_initial = load("manager-b-initial-report.json")
    b_recovery = load("manager-b-recovery-report.json")
    require(b_initial["started"] is True and b_recovery["started"] is False,
            "worker-crash recovery does not auto-boot")
    require(load("b-worker-crash-lease.json")["available"] is True,
            "worker SIGKILL releases kernel lease")
    require(load("b-recovered-vms.json") ==
            [{"id": "vm-c09c", "observed_state": "Failed"}],
            "worker absence reconciles to Failed")
    b_runs = load("b-recovered-runs.json")
    require(len(b_runs) == 1 and b_runs[0]["termination_confirmed_at"] and
            b_runs[0]["termination_evidence"],
            "worker absence is durably confirmed")
    require(load("b-recovered-reservations.json")[0]["live_bytes"] == 0 and
            load("b-recovered-leases.json")[0]["released_at"],
            "confirmed worker absence releases resources")

    for plist_path in evidence.glob("dev.koala.c09c.*.plist"):
        plist = plistlib.loads(plist_path.read_bytes())
        require(plist.get("AbandonProcessGroup") is True,
                f"{plist_path.name} abandons worker process group")
        require(plist.get("ProcessType") == "Interactive" and
                plist.get("LimitLoadToSessionType") == "Aqua",
                f"{plist_path.name} is an interactive Aqua agent")
        require(plist.get("KeepAlive") is False and
                isinstance(plist.get("ExitTimeOut"), int),
                f"{plist_path.name} has finite non-restarting lifetime")
    require(len(list(evidence.glob("dev.koala.c09c.*.plist"))) == 2,
            "both launchd fixtures retained")

    for name in ["a-sqlite-check.txt", "b-sqlite-check.txt"]:
        require((evidence / name).read_text().strip() == "ok",
                f"{name} integrity and foreign keys")
    require("passed" in (evidence / "swift-test.txt").read_text(),
            "full Swift package suite passed")
    require((repository / "docs/contracts/state.sql").read_bytes() ==
            (repository / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes(),
            "frozen schema copies match")
    require("com.apple.security.virtualization" in
            (evidence / "entitlements.plist").read_text(),
            "signed fixture carries virtualization entitlement")
    require((evidence / "codesign-verify.txt").exists(), "strict signature verified")

    for prepare_name in ["prepare-a.json", "prepare-b.json"]:
        prepared = load(prepare_name)
        root = Path(prepared["root"])
        database = root / "state/state.sqlite3"
        connection = sqlite3.connect(database)
        try:
            columns = {row[1] for row in connection.execute("pragma table_info(vms)")}
            require("desired_state" not in columns,
                    f"{prepare_name} has no desired-state reboot loop")
            persisted = "\n".join(str(value) for row in connection.execute(
                "select normalized_json from vm_specs") for value in row)
            require("reconnect" not in persisted.lower(),
                    f"{prepare_name} stores no reconnect secret in spec")
        finally:
            connection.close()
        serial = root / "runtime" / prepared["runID"] / "serial.log"
        require(0 < serial.stat().st_size <= 4 << 20,
                f"{prepare_name} retains bounded serial diagnostics")

    print(json.dumps({"status": "pass", "checks": len(checks), "details": checks}, indent=2))


if __name__ == "__main__":
    main()
