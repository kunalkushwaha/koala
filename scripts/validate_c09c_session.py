#!/usr/bin/env python3
import json
import re
import sys
from datetime import datetime
from pathlib import Path


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: validate_c09c_session.py EVIDENCE")
    evidence = Path(sys.argv[1])
    checks: list[str] = []

    def require(value: bool, label: str) -> None:
        if not value:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    before = json.loads((evidence / "pre-logout-status.json").read_text())
    require(before["response"]["phase"] == "ready", "worker ready before logout")
    require((evidence / "unexpected-live.txt").read_text().strip() == "false" and
            (evidence / "no-autoboot-before-manager.txt").read_text().strip() == "true",
            "new login has no surviving or automatically booted worker")
    lease = json.loads((evidence / "post-login-lease.json").read_text())
    require(lease["available"] is True, "runtime lease released after logout")
    require((evidence / "pre-logout-disk-identity.txt").read_text() ==
            (evidence / "post-login-disk-identity.txt").read_text(),
            "persistent disk file identity and capacity survive logout")
    report = json.loads((evidence / "post-login-manager-report.json").read_text())
    require(report["started"] is False, "post-login recovery does not launch")
    states = json.loads((evidence / "post-login-vms.json").read_text())
    require(len(states) == 1 and states[0]["observed_state"] in {"Stopped", "Failed"},
            "post-login durable state records stopped or interrupted VM")
    require((evidence / "pre-logout-start-count.txt").read_text().strip() == "1" and
            (evidence / "post-login-start-count.txt").read_text() ==
            (evidence / "pre-logout-start-count.txt").read_text(),
            "logout and login add no worker launch")
    require((evidence / "post-login-domain.txt").stat().st_size > 0,
            "new Aqua domain captured")
    if (evidence / "lock-observed.txt").exists():
        require((evidence / "lock-observed.txt").read_text().strip() == "true",
                "screen lock was directly observed")
        require((evidence / "post-lock-status.json").exists(),
                "same worker remained authenticated after lock")
    else:
        transition = (evidence / "system-session-transition.log").read_text().splitlines()

        def events(pattern: str) -> list[tuple[datetime, str]]:
            found = []
            for line in transition:
                if pattern not in line:
                    continue
                match = re.match(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})", line)
                if match is None:
                    raise SystemExit(f"FAIL: timestamp parses for {pattern}")
                found.append((datetime.strptime(match.group(1), "%Y-%m-%d %H:%M:%S.%f"), line))
            return found

        def loginwindow_pid(line: str):
            match = re.search(r"loginwindow\[(\d+):", line)
            return match.group(1) if match else None

        locked = events("sessionUnlocked : 0")
        unlocked = events("sessionUnlocked : 1")
        logout = events("Received a kAELogOutEvent")
        plists = list(evidence.glob("dev.koala.c09c.session.*.plist"))
        require(len(plists) == 1, "exact session plist is retained")
        removal = events(f"removing active service: {plists[0].stem}")
        terminated = events("] termination reported by proc_exit")
        pre_status_time = datetime.fromtimestamp(
            (evidence / "pre-logout-status.json").stat().st_mtime)
        sequences = [
            (lock, unlock, out, removed, ended)
            for lock, lock_line in locked for unlock, unlock_line in unlocked for out, _ in logout
            for removed, _ in removal for ended, line in terminated
            if pre_status_time < lock < unlock < out < removed <= ended
            and f":{before['process']['pid']}]" in line
            and loginwindow_pid(lock_line) == loginwindow_pid(unlock_line)
            and loginwindow_pid(lock_line) is not None
        ]
        require(bool(sequences),
                "system log proves lock/unlock before logout and exact worker session exit")
    print(json.dumps({"status": "pass", "checks": len(checks), "details": checks}, indent=2))


if __name__ == "__main__":
    main()
