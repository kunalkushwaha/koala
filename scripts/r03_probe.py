#!/usr/bin/env python3
"""L18 (#308): when each process of a VM's start first appears, as root in
the harness, for a diagnostic run only (polling costs a little CPU, so
measurement runs don't use it).

    r03_probe.py OUT STOP

Polls /proc every 5 ms until the file STOP exists, and writes to OUT one
`probe SECONDS KIND PID` line each time a process is first seen as one of
these kinds:
sandbox (koala-confine), worker (koala-manager worker), hypervisor
(cloud-hypervisor), virtiofsd, network (koala-net).
"""
import os
import sys
import time


def kind(exe, line):
    name = os.path.basename(exe)
    if name == "koala-manager" and " worker " in f" {line} ":
        return "worker"
    return {"koala-confine": "sandbox", "cloud-hypervisor": "hypervisor",
            "virtiofsd": "virtiofsd", "koala-net": "network"}.get(name)


def main(out_path, stop_path):
    # A process is looked at again each poll: the sandbox forks and then
    # execs the worker or the hypervisor under the same PID, so each kind a
    # PID takes on is written once.
    seen = set()
    with open(out_path, "w", buffering=1) as out:
        while not os.path.exists(stop_path):
            now = time.time()
            for entry in os.listdir("/proc"):
                if not entry.isdigit():
                    continue
                try:
                    exe = os.readlink(f"/proc/{entry}/exe")
                    line = open(f"/proc/{entry}/cmdline", "rb").read().replace(b"\0", b" ").decode(errors="replace")
                except OSError:
                    continue
                k = kind(exe, line)
                if k and (entry, k) not in seen:
                    seen.add((entry, k))
                    out.write(f"probe {now:.3f} {k} {entry}\n")
            time.sleep(0.005)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
