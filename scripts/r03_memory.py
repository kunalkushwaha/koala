#!/usr/bin/env python3
"""R03 (#258): the memory of a VM's run on Linux, as root in the harness.

    r03_memory.py vm GUEST_MIB NAME=RUN...   one line per run
    r03_memory.py manager                    the manager's own memory

A run's processes are its worker (`koala-manager worker --run-dir .../RUN`)
and every process below it: the sandbox (koala-confine), Cloud Hypervisor,
virtiofsd and the network session. Memory is the proportional set size
(PSS), so pages shared between them are counted once. The guest's memory is
the PSS of the mappings exactly GUEST_MIB in size (Cloud Hypervisor's guest
RAM; virtiofsd maps the same memory to serve the guest); the rest is
Koala's overhead.

Prints `mem NAME RUN TOTAL_KIB GUEST_KIB OVERHEAD_KIB PROCESSES` (and one
`proc NAME PID EXE PSS_KIB` per process), or `manager PSS_KIB USS_KIB`.
"""
import os
import sys


def processes():
    found = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid in (os.getpid(), os.getppid()):  # this sampler names the runs
            continue
        try:
            line = open(f"/proc/{pid}/cmdline", "rb").read().replace(b"\0", b" ").decode(errors="replace")
            status = dict(l.split(":", 1) for l in open(f"/proc/{pid}/status").read().splitlines() if ":" in l)
            exe = os.readlink(f"/proc/{pid}/exe")
        except OSError:
            continue
        found[pid] = (int(status["PPid"].strip()), exe, line)
    return found


def tree(procs, root):
    members, frontier = {root}, [root]
    while frontier:
        parent = frontier.pop()
        for pid, (ppid, _, _) in procs.items():
            if ppid == parent and pid not in members:
                members.add(pid)
                frontier.append(pid)
    return sorted(members)


def rollup(pid):
    fields = {}
    for line in open(f"/proc/{pid}/smaps_rollup"):
        parts = line.split()
        if parts[0].endswith(":") and len(parts) >= 2 and parts[1].isdigit():
            fields[parts[0][:-1]] = int(parts[1])
    return fields


def pss(pid):
    return rollup(pid).get("Pss", 0)


def guest_pss(pid, guest_kib):
    """The PSS of the mappings exactly the guest's size."""
    total, size = 0, None
    for line in open(f"/proc/{pid}/smaps"):
        fields = line.split()
        if fields[0] == "Size:":
            size = int(fields[1])
        elif fields[0] == "Pss:" and size == guest_kib:
            total += int(fields[1])
    return total


def workers(procs):
    return {pid: line for pid, (_, exe, line) in procs.items()
            if exe.endswith("/koala-manager") and " worker " in f" {line} "}


def main(argv):
    procs = processes()
    if argv[0] == "manager":
        for pid, (_, exe, line) in procs.items():
            if exe.endswith("/koala-manager") and " worker " not in f" {line} ":
                # PSS falls as workers (the same program) share its pages;
                # its private memory (USS) is its own.
                r = rollup(pid)
                print("manager", r.get("Pss", 0), r.get("Private_Clean", 0) + r.get("Private_Dirty", 0))
        return
    guest_kib = int(argv[1]) * 1024
    by_run = workers(procs)
    for pair in argv[2:]:
        name, run = pair.split("=", 1)
        roots = [pid for pid, line in by_run.items() if run and f"/{run}" in line]
        if len(roots) != 1:
            print("mem", name, run or "-", "missing", len(roots))
            continue
        # The worker runs inside its sandbox (koala-confine): the run's
        # processes start at the sandbox.
        root = roots[0]
        while procs.get(procs[root][0], (0, "", ""))[1].endswith("/koala-confine"):
            root = procs[root][0]
        members = tree(procs, root)
        total = guest = 0
        for pid in members:
            try:
                p, g = pss(pid), guest_pss(pid, guest_kib)
            except OSError:
                continue
            total, guest = total + p, guest + g
            print("proc", name, pid, os.path.basename(procs[pid][1]), p)
        print("mem", name, run, total, guest, total - guest, len(members))


if __name__ == "__main__":
    main(sys.argv[1:])
