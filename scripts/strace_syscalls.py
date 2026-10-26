#!/usr/bin/env python3
"""L04B2/L04B3: the syscalls a program made, from an `strace -f -qq -o` trace.

  strace_syscalls.py PROGRAM_SUBSTRING TRACE [TRACE...]

Follows every process that exec'd a path containing PROGRAM_SUBSTRING, and
the threads and children it then cloned, from that execve on. strace -f
splits a call another thread interrupts ("name(... <unfinished ...>", then
"<... name resumed> ... = result"): both forms are read, including clone
results on resumed lines (missing those lost libdispatch's threads, L04B2).
Prints one name per line, sorted, and the process count on stderr.
"""
import re
import sys

program = sys.argv[1]
names, followed = set(), 0
for trace in sys.argv[2:]:
    tracked, pending = set(), set()
    for line in open(trace, errors="replace"):
        resumed = re.match(r"(\d+)\s+<\.\.\. ([a-z0-9_]+) resumed>(.*)", line)
        if resumed:
            pid, name, rest = int(resumed.group(1)), resumed.group(2), resumed.group(3)
            if name == "execve" and pid in pending:
                pending.discard(pid)
                if re.search(r"=\s*0\s*$", rest):
                    tracked.add(pid)
            elif pid in tracked:
                child = re.search(r"=\s*(\d+)\s*$", rest)
                if name in ("clone", "clone3", "fork", "vfork") and child:
                    tracked.add(int(child.group(1)))
            continue
        m = re.match(r"(\d+)\s+([a-z0-9_]+)\((.*)", line)
        if not m:
            continue
        pid, name, rest = int(m.group(1)), m.group(2), m.group(3)
        if name == "execve" and program in rest.split(",")[0]:
            if rest.rstrip().endswith("<unfinished ...>"):
                pending.add(pid)
            elif re.search(r"=\s*0\s*$", rest):
                tracked.add(pid)
            continue
        if pid in tracked:
            names.add(name)
            child = re.search(r"=\s*(\d+)\s*$", rest)
            if name in ("clone", "clone3", "fork", "vfork") and child:
                tracked.add(int(child.group(1)))
    followed += len(tracked)
print(f"{len(names)} syscalls from {followed} processes and threads", file=sys.stderr)
print("\n".join(sorted(names)))
