#!/usr/bin/env python3
"""Independent checks over W09B2 evidence: the persistent lean localhost
service journey on the production manager."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    cases = evidence / "cases"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W09B2 validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name):
        return text(f"{name}.exit").strip()

    def js(name):
        return json.loads(text(name) or "null")

    lan = (evidence / "host-lan.txt").read_text().strip()

    # AC1: the service and everyday use.
    require(code("volume-create") == "0" and code("create") == "0" and code("start") == "0",
            f"volume, create -f and start: {text('create.err')} {text('start.err')}")
    authority = [l for l in text("create.err").splitlines() if l.startswith(("publish ", "volume ", "mount "))]
    require(len(authority) == 4 and any("(loopback)" in l for l in authority),
            f"create printed the requested authority: {authority}")
    first = js("page-1.json") or []
    require(len(first) == 1 and first[0]["hostAddress"] == "127.0.0.1" and first[0]["hostPort"] > 0
            and first[0]["reply"].strip() == "site-v1", f"the RO share's page on the loopback publication: {first}")
    inspect = js("page-1-inspect.json")
    require(isinstance(inspect.get("primaryExecutionId"), str), f"inspect names the primary execution: {inspect.get('primaryExecutionId')}")
    require(code("exec-write") == "0" and text("exec-write.out") == "visits-42\n"
            and text("host-report.txt") == "report-ok\n", "the volume and the RW share take writes")
    require(code("exec-ro") == "0" and text("exec-ro.out") == "refused\n", "a write to the RO share fails")
    require(code("logs-primary") == "0", f"logs reads the primary: {text('logs-primary.err')}")
    require(code("console") == "0" and len(text("console.out")) > 100, "console shows the serial ring")
    stats = js("stats.out")
    require(code("stats") == "0" and stats["host"]["mode"] == "service", f"stats: {stats}")
    require(code("cp-out") == "0" and text("cp-out.host") == "visits-42\n", "cp out of the volume")

    # AC2: across a manager SIGKILL.
    require("detached" in text("long.err") and code("long.exit") == "0" or code("long") == "0",
            f"SIGTERM detached the long exec: {text('long.err')}")
    # Since C09F1 a restarted manager rebuilds the run's network (W09B2A):
    # the VM stays Running, attached, and serves on the same host port.
    after = js("page-2-inspect.json")
    second = js("page-2.json") or []
    require(after["observedState"] == "Running" and after["network"]["attached"] is True
            and len(second) == 1 and second[0]["hostPort"] == first[0]["hostPort"]
            and second[0]["reply"].strip() == "site-v1",
            f"after the restart the VM is Running and serves on its port (C09F1): {after['observedState']} {second}")
    require(code("long-attach") == "6" and "long-done" in text("long-attach.out"),
            f"attach after the restart returns the detached exec's result: {code('long-attach')} {text('long-attach.out')}")
    require(code("logs-after") == "0" and code("stats-after") == "0"
            and code("exec-after") == "0" and text("exec-after.out") == "visits-42\n"
            and code("cp-after") == "0" and text("cp-after.host") == "visits-42\n",
            f"logs, stats, exec and cp after the restart: {text('exec-after.err')} {text('cp-after.err')}")

    # AC3: the stopped-only network edit.
    require(code("update-running") == "1", f"update of a running VM is refused: {text('update-running.err')}")
    unchanged = js("inspect-unchanged.out")
    require(len(unchanged["spec"]["network"]["publish"]) == 1, "the refused update left the spec unchanged")
    edited = text("update-stopped.err")
    require(code("stop") == "0" and code("update-stopped") == "0"
            and edited.index("publish tcp 0.0.0.0:0 -> 8080 (lan)") < edited.index("accepted operation"),
            f"update after stop applies, authority printed first: {edited}")
    third = js("page-3.json") or []
    require(code("start-2") == "0" and len(third) == 2, f"two publications after the edit: {third}")
    for entry in third:
        if entry["hostAddress"] == "0.0.0.0" and lan == "none":
            continue
        require(entry["reply"].strip() == "site-v1", f"{entry['hostAddress']}:{entry['hostPort']} serves the page: {entry}")

    # AC4: volume data outlives the VM; everything is removed.
    require(code("rm") == "0" and code("create-2") == "0" and code("start-web2") == "0", "the second VM with the same volume")
    require(code("read-volume") == "0" and text("read-volume.out") == "visits-42\n",
            f"the volume's data survived the first VM's removal: {text('read-volume.out')}")
    require(code("rm-web2") == "0" and code("volume-rm") == "0", "cleanup")
    require(js("list-final.out")["items"] == [] and js("volumes-final.out")["items"] == [], "nothing remains")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"W09B2 validation passed: {count} checks")


if __name__ == "__main__":
    main()
