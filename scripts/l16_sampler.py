#!/usr/bin/env python3
"""L16: one telemetry sample a minute, as root, for the endurance campaign
(docs/tasks/L16.md). Runs in its own system unit, so it outlives the user's
session. Appends one JSON object per sample to OUT/telemetry.jsonl: the
driver's stage (OUT/stage.json); per process kind of the user's Koala
processes, their count, summed PSS (KiB), descriptors, sockets and threads;
zombies; the user slice's memory; TCP and UDP listeners per kind; the state
database, its WAL, its row count, and the sizes of the data root's parts;
the file system's free space; the host's load and MemAvailable.

  l16_sampler.py OUT USER [INTERVAL]
"""
import json
import os
import pwd
import re
import sqlite3
import subprocess
import sys
import time

OUT, USER = sys.argv[1], sys.argv[2]
INTERVAL = float(sys.argv[3]) if len(sys.argv) > 3 else 60
ACCOUNT = pwd.getpwnam(USER)
DATA = os.path.join(ACCOUNT.pw_dir, ".local/share/koala")
DB = os.path.join(DATA, "state", "state.sqlite3")


def kind(exe, line, parent_is_confine):
    base = os.path.basename(exe)
    if base == "koala-manager":
        return "worker" if "worker --run-dir" in line else "manager"
    if base == "koala-confine":
        return "confine-inner" if parent_is_confine else "confine-outer"
    if base == "koala-net":
        return "net-session" if "--production" in line else "net-device" if "--vhost-user" in line else "net-other"
    return {"cloud-hypervisor": "hypervisor", "virtiofsd": "virtiofsd", "koala-broker": "broker"}.get(base)


def processes():
    found = []
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            if os.stat(f"/proc/{name}").st_uid != ACCOUNT.pw_uid:
                continue
            fields = open(f"/proc/{name}/stat").read().rsplit(")", 1)[1].split()
            entry = {"pid": int(name), "state": fields[0], "ppid": int(fields[1]), "threads": int(fields[17])}
            if fields[0] == "Z":
                found.append({**entry, "exe": "", "line": ""})
                continue
            entry["exe"] = os.readlink(f"/proc/{name}/exe")
            entry["line"] = open(f"/proc/{name}/cmdline", "rb").read().replace(b"\0", b" ").decode(errors="replace")
            found.append(entry)
        except OSError:
            continue
    return found


def pss(pid):
    try:
        for line in open(f"/proc/{pid}/smaps_rollup"):
            if line.startswith("Pss:"):
                return int(line.split()[1])
    except OSError:
        pass
    return 0


def descriptors(pid):
    total = sockets = 0
    try:
        for fd in os.listdir(f"/proc/{pid}/fd"):
            total += 1
            try:
                sockets += os.readlink(f"/proc/{pid}/fd/{fd}").startswith("socket:")
            except OSError:
                pass
    except OSError:
        pass
    return total, sockets


def listeners(pids):
    text = subprocess.run(["ss", "-Hltnup"], capture_output=True, text=True).stdout
    counts = {}
    for line in text.splitlines():
        for pid in map(int, re.findall(r"pid=(\d+)", line)):
            if pid in pids:
                counts[pids[pid]] = counts.get(pids[pid], 0) + 1
    return counts


def size(path):
    try:
        return os.stat(path).st_size
    except OSError:
        return 0


def allocated(root):
    total = 0
    for directory, _, names in os.walk(root):
        for name in names:
            try:
                total += os.lstat(os.path.join(directory, name)).st_blocks * 512
            except OSError:
                pass
    return total


def rows():
    try:
        database = sqlite3.connect(f"file:{DB}?mode=ro", uri=True, timeout=5)
        tables = [r[0] for r in database.execute("SELECT name FROM sqlite_master WHERE type='table'")]
        counts = {t: database.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0] for t in tables}
        pages = database.execute("PRAGMA page_count").fetchone()[0]
        database.close()
        return counts, pages
    except sqlite3.Error as error:
        return {"error": str(error)}, 0


def memory():
    values = {}
    for line in open("/proc/meminfo"):
        key, value = line.split(":", 1)
        if key in ("MemTotal", "MemAvailable"):
            values[key] = int(value.split()[0])
    return values


def slice_memory():
    for path in (f"/sys/fs/cgroup/user.slice/user-{ACCOUNT.pw_uid}.slice/memory.current",):
        try:
            return int(open(path).read())
        except OSError:
            pass
    return None


def sample():
    every = processes()
    by_pid = {p["pid"]: p for p in every}
    kinds, pid_kind = {}, {}
    for p in every:
        if p["state"] == "Z":
            continue
        parent = by_pid.get(p["ppid"], {})
        k = kind(p["exe"], p["line"], os.path.basename(parent.get("exe", "")) == "koala-confine")
        if not k:
            continue
        pid_kind[p["pid"]] = k
        fds, socks = descriptors(p["pid"])
        entry = kinds.setdefault(k, {"count": 0, "pssKiB": 0, "fds": 0, "sockets": 0, "threads": 0})
        entry["count"] += 1
        entry["pssKiB"] += pss(p["pid"])
        entry["fds"] += fds
        entry["sockets"] += socks
        entry["threads"] += p["threads"]
    counts, pages = rows()
    disk = os.statvfs(DATA if os.path.exists(DATA) else "/")
    try:
        stage = json.load(open(os.path.join(OUT, "stage.json")))
    except (OSError, ValueError):
        stage = {}
    return {
        "time": time.time(),
        "stage": stage.get("stage"), "minute": stage.get("minute"),
        "kinds": kinds,
        "zombies": sum(1 for p in every if p["state"] == "Z"),
        "listeners": listeners(pid_kind),
        "sliceMemory": slice_memory(),
        "db": {"bytes": size(DB), "walBytes": size(DB + "-wal"), "pages": pages,
               "rows": sum(v for v in counts.values() if isinstance(v, int)), "tables": counts},
        "data": {part: allocated(os.path.join(DATA, part)) for part in
                 ("storage", "state/logs", "artifacts", "scratch", "logs")},
        "freeBytes": disk.f_bavail * disk.f_frsize,
        "load": os.getloadavg(),
        "memory": memory(),
    }


def main():
    path = os.path.join(OUT, "telemetry.jsonl")
    while True:
        started = time.time()
        try:
            record = sample()
        except Exception as error:  # a sample that fails is recorded, never fatal
            record = {"time": time.time(), "error": repr(error)}
        with open(path, "a") as handle:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
        time.sleep(max(1.0, INTERVAL - (time.time() - started)))


if __name__ == "__main__":
    main()
