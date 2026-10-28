#!/usr/bin/env python3
"""Independent checks over W09A2A evidence: volume round-trip, console,
stats, and creation by authority flags on a real guest."""
import json
import re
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
            raise SystemExit(f"W09A2A validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def raw(name):
        path = cases / name
        return path.read_bytes() if path.exists() else b""

    def code(name):
        return text(f"{name}.exit").strip()

    def js(name):
        return json.loads(text(f"{name}.out") or "{}")

    # AC1: the volume round-trip.
    require(code("volume-create") == "0", f"volume create succeeds: {text('volume-create.err')}")
    items = js("volume-list-1").get("items", [])
    data = [v for v in items if v["name"] == "data"]
    require(len(data) == 1 and data[0]["state"] == "ready" and data[0]["capacityBytes"] == 256 << 20,
            f"the volume is listed ready at 256 MiB: {items}")
    require("data" in text("volume-list-human.out") and "ready" in text("volume-list-human.out"), "the human list shows it")
    require(code("volume-rm-missing") != "0" and "no volume" in text("volume-rm-missing.err"), "an unknown volume is reported")
    require(code("volume-rm-referenced") != "0", f"a volume referenced by a VM cannot be removed: {code('volume-rm-referenced')}")
    require(code("rm-web") == "0" and code("volume-rm") == "0", "after the VM is removed the volume can be")
    require(js("volume-list-2").get("items") == [], "the volume is gone")

    # AC3: creation by flags.
    err = text("create.err")
    lines = err.splitlines()
    authority = [l for l in lines if l.startswith(("publish ", "volume ", "mount "))]
    accepted = next((i for i, l in enumerate(lines) if l.startswith("accepted operation")), None)
    require(code("create") == "0" and accepted is not None, f"the flag-based create was accepted: {err}")
    require(authority == ["publish tcp 127.0.0.1:0 -> 8080 (loopback)", "publish tcp 0.0.0.0:0 -> 8080 (lan)",
                          "volume data -> /data (rw)", f"mount {lines_mount(lines)} -> /workspace (ro)"]
            and all(lines.index(l) < accepted for l in authority),
            f"the authority lines were printed before submission: {authority}")
    spec = js("inspect-created")["spec"]
    require(len(spec["network"]["publish"]) == 2 and spec["volumes"][0]["name"] == "data"
            and spec["shares"][0]["readOnly"] is True and spec["shares"][0]["destination"] == "/workspace",
            f"the spec carries the publication, volume and share: {spec}")
    require(code("start") == "0", f"the VM starts: {text('start.err')}")
    running = js("inspect-running")["network"]
    require(running["attached"] is True and len(running["published"]) == 2
            and all(p["hostPort"] > 0 for p in running["published"]), f"the publications are bound: {running}")
    lan = text("../host-lan.txt").strip()
    for entry in json.loads(text("reach.json")):
        if entry["hostAddress"] == "0.0.0.0" and lan == "none":
            continue
        require(entry["reply"] == "flag-ok", f"the published port {entry['hostAddress']}:{entry['hostPort']} reaches the guest: {entry}")
    require(code("guest-volume") == "0" and "written" in text("guest-volume.out"), f"the volume is mounted and writable: {text('guest-volume.out')}")
    require(code("guest-mount") == "0" and "shared-hello" in text("guest-mount.out"), f"the mount is readable and read-only: {text('guest-mount.out')} {code('guest-mount')}")

    # AC2: console and stats.
    console = raw("console.out")
    require(code("console") == "0" and len(console) > 200, "console shows the serial ring")
    require(b"\x1b" not in console, "the human console output is escaped")
    require(console.count(b"\n") > 20 and b"\\u{d}\\u{a}" not in console,
            "serial CR LF line ends render as lines, not escapes")
    require(code("console-json") == "0" and raw("console-json.out").lstrip().startswith(b"{"), "console --json emits JSON")
    stopped = js("stats-stopped")
    require(stopped["host"] is None and stopped["guest"]["available"] is False and stopped["provenance"] == "manager-reservations",
            f"stats before start: no host data, guest unavailable: {stopped}")
    live = js("stats-running")
    require(live["host"]["guestMemoryBytes"] == 512 << 20 and live["host"]["mode"] == "environment"
            and live["currentRunId"] and live["sampledAt"], f"stats during the run report the admitted reservations: {live}")
    human = text("stats-human.out")
    # W12: the readable stats view, as InspectRendererTests pins it. Since W17
    # a running guest's own figures appear, marked as the guest's word.
    require("512 MiB for the guest" in human and ("reported by the guest, not verified" in human
            or "no figures from inside the guest" in human), f"the human stats view: {human}")
    require(js("stats-after")["host"] is None, "stats after stop: no host data")
    require(code("httpd") in ("130",), f"the attached httpd exec was cancelled by Ctrl-C: {code('httpd')}")
    require(text("workers-final.txt").split() == [], "no worker remains")
    print(f"W09A2A validation passed: {count} checks")


def lines_mount(lines):
    """The mount line's host path is the harness's temporary share."""
    for line in lines:
        m = re.match(r"mount (\S+) -> /workspace \(ro\)", line)
        if m:
            return m.group(1)
    return "<missing>"


if __name__ == "__main__":
    main()
