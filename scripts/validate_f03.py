#!/usr/bin/env python3
import argparse
import json
import plistlib
from pathlib import Path


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(f"F03 verification failed: {message}")


def load(path: Path) -> dict:
    return json.loads(path.read_text())


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", choices=("crash", "session"), required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    args = parser.parse_args()
    evidence = args.evidence

    if args.mode == "crash":
        initial = load(evidence / "initial-status.json")
        cli = load(evidence / "cli-status.json")
        post_cli = load(evidence / "post-cli-status.json")
        crashed = load(evidence / "after-manager-crash-status.json")
        reattached = load(evidence / "reattached-status.json")
        identities = [initial, cli, post_cli, crashed, reattached]
        require(all(item["runID"] == initial["runID"] for item in identities), "run UUID changed")
        require(all(item["workerPID"] == initial["workerPID"] for item in identities), "worker changed")
        require(all(item["helperPID"] == initial["helperPID"] for item in identities), "helper changed")
        require(all(item["phase"] == "ready" for item in identities), "worker was not ready")
        require(not load(evidence / "initial-lease.json")["available"], "live worker did not hold disk")
        require(
            not load(evidence / "after-manager-crash-lease.json")["available"],
            "manager crash released live worker disk",
        )
        helper_dead = load(evidence / "helper-dead-status.json")
        require(not helper_dead["helperAlive"], "helper crash was not observed")
        require(load(evidence / "explicit-stop-lease.json")["available"], "service stop retained disk")
        require(load(evidence / "explicit-stop-state.json")["phase"] == "stopped", "stop not recorded")
        require(load(evidence / "worker-crash-lease.json")["available"], "worker crash retained disk")
        require(
            load(evidence / "post-worker-crash-state.json")["phase"] == "interrupted",
            "worker crash was not reconciled",
        )
        journal_one = (evidence / "journal-one.ndjson").read_text()
        journal_two = (evidence / "journal-two.ndjson").read_text()
        require("manager-reattached" in journal_one, "replacement manager did not record reattach")
        require("manager-no-autoboot" in journal_two, "interrupted run was automatically booted")
        plist_path = next(evidence.glob("dev.koala.f03.a.*.plist"))
        with plist_path.open("rb") as source:
            plist = plistlib.load(source)
        require(plist["AbandonProcessGroup"] is True, "AbandonProcessGroup is not true")
        require(plist["ProcessType"] == "Interactive", "ProcessType is not Interactive")
        require(plist["LimitLoadToSessionType"] == "Aqua", "job is not Aqua-scoped")
        require(plist["KeepAlive"] is False, "manager would auto-restart")
        require("pid =" in (evidence / "launchctl-initial.txt").read_text(), "launchd state missing PID")
        report = {
            "schemaVersion": 1,
            "mode": "crash",
            "status": "ok",
            "checks": 21,
            "runID": initial["runID"],
            "workerPID": initial["workerPID"],
            "helperPID": initial["helperPID"],
            "selectedOwnership": "LaunchAgent-AbandonProcessGroup",
        }
    else:
        pre_lock = load(evidence / "pre-lock-status.json")
        post_lock = load(evidence / "post-lock-status.json")
        require(pre_lock["runID"] == post_lock["runID"], "lock changed run UUID")
        require(pre_lock["workerPID"] == post_lock["workerPID"], "lock changed worker")
        require(pre_lock["helperPID"] == post_lock["helperPID"], "lock changed helper")
        post_login = load(evidence / "post-login-state.json")
        require(post_login["phase"] in ("stopped", "interrupted"), "logout left run live")
        require(load(evidence / "post-login-lease.json")["available"], "logout retained disk lease")
        require((evidence / "no-autoboot.txt").read_text().strip() == "true", "login auto-booted VM")
        require((evidence / "unexpected-live.txt").read_text().strip() == "false", "old worker authenticated after logout")
        require((evidence / "lock-observed.txt").read_text().strip() == "true", "screen lock was not observed")
        before_domain = (evidence / "pre-logout-domain.txt").read_text()
        after_domain = (evidence / "post-login-domain.txt").read_text()
        require(before_domain != after_domain, "login session domain did not change")
        report = {
            "schemaVersion": 1,
            "mode": "session",
            "status": "ok",
            "checks": 11,
            "runID": pre_lock["runID"],
        }

    (evidence / f"{args.mode}-report.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    main()
