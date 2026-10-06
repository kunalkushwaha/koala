#!/usr/bin/env python3
"""Independent checks over S01C3 + W09B5 evidence: the developer-attended
route, VPN, interface and sleep/wake session, from host-timestamped logs."""
import json
import re
import sys
from pathlib import Path

TARGET = "1.0.0.1/32"


def main():
    evidence = Path(sys.argv[1])
    cases, probes = evidence / "cases", evidence / "probes"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S01C3 validation failed: {message}")

    def text(path):
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name):
        return text(cases / f"{name}.exit").strip()

    def js(path):
        try:
            return json.loads(text(path) or "null") or {}
        except json.JSONDecodeError:
            return {}

    def timeline(path):
        events = []
        for line in text(path).splitlines():
            stamp, _, rest = line.partition(" ")
            try:
                events.append((float(stamp), rest.strip()))
            except ValueError:
                pass
        return events

    steps = timeline(evidence / "steps.log")
    names = [name.split()[0] for _, name in steps]
    manager = timeline(evidence / "manager-ts.log")
    revisions = [(t, int(m.group(1))) for t, line in manager
                 if (m := re.search(r"host routes revision (\d+):", line))]
    uncertain = [(t, line) for t, line in manager if "host routes uncertain" in line]
    udp, tcp, http, ticks = (timeline(probes / f"{n}.log") for n in ("udp", "tcp", "http", "ticks"))
    dry = "dry-run" in names

    def at(name):
        # "woke" is logged when the script reads the wake from the power log
        # (polled every 2 s); the wake itself is the time that entry records.
        if name == "woke":
            line = next(n for _, n in steps if n.split()[0] == "woke")
            if m := re.search(r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4})", line):
                from datetime import datetime
                return datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S %z").timestamp()
        return next(t for t, n in steps if n.split()[0] == name)

    def window(events, start, end, token):
        return [line for t, line in events if start <= t < end and line.startswith(token)]

    require(code("create") == "0" and code("start") == "0", f"the service VM: {text(cases / 'start.err')}")
    first = steps[0][0] if steps else float("inf")
    require(window(udp, 0, first, "udp-ok") and window(tcp, 0, first, "tcp-rx")
            and window(http, 0, first, "http-200"),
            "before the session the guest reaches 1.0.0.1 over UDP and TCP and the service answers")

    if not dry:
        require("cleanup" in names and "DONE" in names, f"the privileged session completed: {names}")
        order = ["public-route-add", "public-route-delete", "private-route-add", "private-route-delete",
                 "utun-up", "utun-down", "flood-start", "flood-end", "wifi-off", "wifi-on", "sleep-request"]
        require(all(n in names for n in order), f"every step ran: {names}")
        require("woke" in names, "the host slept and woke (sleep-not-observed is a blocker)")

        # S01C3 AC1: a newer revision after each change, in order.
        changes = ["public-route-add", "public-route-delete", "private-route-add", "private-route-delete",
                   "utun-up", "utun-down", "wifi-off", "wifi-on", "woke"]
        bounds = [at(n) for n in changes] + [at("DONE")]
        last = 0
        for index, name in enumerate(changes):
            start = bounds[index] - (2 if name == "utun-up" else 0)  # utun-up is logged after the route exists
            # Credited to this step only up to the next step's start.
            later = [(t, r) for t, r in revisions if start <= t < bounds[index + 1] and r > last]
            require(later, f"a newer route revision after {name}")
            last = max(r for _, r in later)
        asleep = [t for t, line in uncertain if "system sleep" in line and t >= at("sleep-request") - 1]
        awake = [t for t, line in uncertain if "system wake" in line and t >= at("sleep-request")]
        after_wake = [t for t, _ in revisions if awake and t > awake[0]]
        require(awake and after_wake and awake[0] < after_wake[0],
                f"wake logs uncertain before the next revision: sleep={asleep[:1]} wake={awake[:1]} next={after_wake[:1]}")

        # S01C3 AC2: 1.0.0.1/32 prohibited -> the open flow closes, new dials fail; then recovery.
        for add, remove, label in (("public-route-add", "public-route-delete", "host route"),
                                   ("utun-up", "utun-down", "utun split route")):
            start, end = at(add), at(remove)
            inside = window(udp, start + 2, end, "udp-")
            require(inside and all(line == "udp-fail" for line in inside),
                    f"new UDP flows fail while the {label} prohibits {TARGET}: {inside}")
            require(window(tcp, start - 1, start + 5, "tcp-closed"),
                    f"the open TCP flow closed when the {label} appeared")
            require(not window(tcp, start + 2, end, "tcp-rx"),
                    f"no TCP response arrived while the {label} was present")
            recovered_end = steps[names.index(remove) + 1][0] if names.index(remove) + 1 < len(steps) else end + 30
            require(window(udp, end + 1, recovered_end, "udp-ok") and window(tcp, end + 1, recovered_end, "tcp-rx"),
                    f"UDP and TCP recover after the {label} is removed")
        utun_name = next((m.group(0) for _, n in steps if n.startswith("utun-up")
                          for m in [re.search(r"utun\d+", n)] if m), "")
        snapshot = js(evidence / "routes-utun.json")
        require(utun_name in snapshot.get("vpnInterfaces", []) and TARGET in snapshot.get("prohibitedPrefixes", []),
                f"the independent scan classifies {utun_name} as VPN and prohibits {TARGET}: "
                f"{snapshot.get('vpnInterfaces')} {TARGET in snapshot.get('prohibitedPrefixes', [])}")

        # S01C3 AC3: the flood, provoked or not, leaves nothing suspended.
        flood = [line for t, line in uncertain if at("flood-start") <= t < at("wifi-off")]
        (evidence / "flood-outcome.txt").write_text(
            ("provoked: " + "; ".join(flood)) if flood else "not provoked: no uncertainty during the flood\n")
        require(window(udp, at("flood-end") + 3, at("wifi-off"), "udp-ok"), "UDP flows after the flood")

        # S01C3 AC4: the host is restored.
        after = text(evidence / "netstat-after.txt")
        require(not re.search(r"^1\.0\.0\.1\s", after, re.M) and "10.211" not in after and "10.212" not in after
                and "10.254.254" not in after, "no test route remains")
        require("On" in text(evidence / "wifi-after.txt"), f"Wi-Fi is on: {text(evidence / 'wifi-after.txt')}")

        # W09B5 AC2: the service answers after every step (it may pause in sleep).
        for index, name in enumerate(changes):
            require(window(http, bounds[index], bounds[index + 1] + 5, "http-200"),
                    f"the published service answered after {name}")

    # W09B5 AC1: the attached exec survived everything.
    numbers = [int(line[5:]) for _, line in ticks if line.startswith("tick-")]
    require(text(probes / "ticks.exit").strip() == "0" and ticks and ticks[-1][1] == "ticks-done"
            and numbers == list(range(1, len(numbers) + 1)),
            f"the attached exec ran throughout and exited 0: exit={text(probes / 'ticks.exit').strip()} last={ticks[-1:]} n={len(numbers)}")
    require(window(udp, (steps[-1][0] if steps else 0), float("inf"), "udp-ok"), "UDP works at the end")

    # W09B5 AC3: the CLI after the session; cleanup.
    require(js(cases / "inspect-after.out").get("observedState") == "Running",
            f"the VM is Running: {js(cases / 'inspect-after.out').get('observedState')}")
    require(code("exec-after") == "0" and text(cases / "exec-after.out") == "after-ok\n", "exec after the session")
    require(code("logs-after") == "0" and "after-ok" in text(cases / "logs-after.out"), "logs after the session")
    require(code("stats-after") == "0" and code("stop") == "0" and code("rm") == "0", "stats, stop and rm")
    require(js(cases / "list-final.out").get("items") == [], "no VM remains")
    require(text(evidence / "workers-final.txt").split() == [], "no worker remains")
    print(f"S01C3 validation passed: {count} checks{' (dry run)' if dry else ''}")


if __name__ == "__main__":
    main()
