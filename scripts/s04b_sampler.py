#!/usr/bin/env python3
"""S04B (#256): one telemetry sample a minute on the Mac, for the endurance
campaign (docs/tasks/S04B.md). Ported from l16_sampler.py. Runs as the user
(no root), under `caffeinate -is`, beside the driver. Appends one JSON object
per sample to OUT/telemetry.jsonl:
  - the driver's stage and minute (OUT/stage.json);
  - per process kind of the installed Koala (manager, worker, net, broker,
    extractor, transfer, cli) and of the Virtualization processes that were
    not running at setup (vz): count, physical footprint and resident size
    (KiB), descriptors, sockets and threads, from libproc (ps's rss when a
    call fails, counted in `fallbacks`);
  - zombies that weren't there at setup; TCP and UDP listeners per kind
    (lsof); every 15 minutes, Unix sockets per kind (lsof -U), and every 10
    minutes the Virtualization processes that hold a file under the storage
    root (lsof);
  - the state database (read only), its WAL and row count; the sizes of the
    data roots' parts (APFS allocation, st_blocks), the network diagnostics
    and run directories by count; the storage volume's free space;
  - the host: load, vm_stat, memory_pressure's free percentage, swap,
    power source, thermal notes and the lid (AppleClamshellState).

  s04b_sampler.py OUT [INTERVAL]        one sample every INTERVAL s (default 60)
                                        until OUT/sampler.stop exists
  s04b_sampler.py --once OUT [--db DB]  one sample to stdout, nothing written
                                        (DB: read a copy of the state database)

OUT/baseline.json (the driver's `baseline` phase) names the processes that
were running at setup: Docker Desktop's Virtualization process is not Koala's.
S04B_CONFIG: manager.json (default the user's).
"""
import ctypes
import json
import os
import re
import sqlite3
import struct
import subprocess
import sys
import time

CONFIG_PATH = os.environ.get("S04B_CONFIG") or os.path.expanduser(
    "~/Library/Application Support/Koala/manager.json")
KOALA_ROOT = os.path.dirname(CONFIG_PATH)
VERSIONS = os.path.join(KOALA_ROOT, "versions") + "/"
KOALA_CLI = os.environ.get("S04B_KOALA", "")
VZ = "com.apple.Virtualization.VirtualMachine"
LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
LIBPROC.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
LIBPROC.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
RUSAGE_INFO_V2, PROC_PIDLISTFDS, PROC_PIDTASKINFO, PROX_FDTYPE_SOCKET = 2, 1, 4, 2


def config():
    return json.load(open(CONFIG_PATH))


def baseline(out):
    try:
        return json.load(open(os.path.join(out, "baseline.json")))
    except (OSError, ValueError):
        return {}


# --- processes -----------------------------------------------------------------

def processes():
    """Every process: pid, ppid, stat, start (lstart), rss (KiB), command."""
    text = subprocess.run(["ps", "-axo", "pid=,ppid=,stat=,rss=,lstart=,command="],
                          capture_output=True, text=True).stdout
    found = []
    for line in text.splitlines():
        parts = line.split(None, 9)
        if len(parts) < 9:
            continue
        found.append({"pid": int(parts[0]), "ppid": int(parts[1]), "state": parts[2], "rss": int(parts[3]),
                      "start": " ".join(parts[4:9]), "command": parts[9] if len(parts) > 9 else ""})
    return found


# A Virtualization process that started after setup is another app's (the
# Claude desktop app's VM, a Docker Desktop restart) when it holds disk images
# outside Koala's storage and none inside it. Decided once per process; one
# that holds neither yet (still starting) stays Koala's and is asked again.
FOREIGN_VZ = {}
DISK_IMAGE = re.compile(r"\.(img|raw|ext4|qcow2|dmg|asif)$")


def foreign_vz(p, storage):
    key = f"{p['pid']} {p['start']}"
    if key in FOREIGN_VZ:
        return FOREIGN_VZ[key]
    root = os.path.realpath(storage).rstrip("/") + "/" if storage else None
    names = [line[1:] for line in subprocess.run(["lsof", "-Fn", "-p", str(p["pid"])], capture_output=True,
                                                 text=True).stdout.splitlines() if line.startswith("n")]
    if root and any(os.path.realpath(n).startswith(root) or n.startswith(root) for n in names):
        FOREIGN_VZ[key] = False
    elif any(DISK_IMAGE.search(n) for n in names):
        FOREIGN_VZ[key] = True
    return FOREIGN_VZ.get(key, False)


def kind(p, known_vz, storage=None):
    """The Koala kind of a process, or None. A Virtualization process counts
    only when it was not running at setup (`known_vz`: "pid start" keys) and
    isn't another app's (foreign_vz)."""
    command = p["command"]
    if VZ in command:
        return None if f"{p['pid']} {p['start']}" in known_vz or foreign_vz(p, storage) else "vz"
    if KOALA_CLI and command.startswith(KOALA_CLI + " "):
        return "cli"
    if "/koala-transfer" in command.split(" --", 1)[0]:
        return "transfer"
    if not command.startswith(VERSIONS):
        return None
    if "/KoalaNet.app/Contents/MacOS/koala-net" in command:
        return "net"
    if "/KoalaBroker.app/Contents/MacOS/koala-broker" in command:
        return "broker"
    if "/KoalaImageExtractor.app/" in command:
        return "extractor"
    if "/koala-manager worker" in command:
        return "worker"
    if "/koala-manager" in command:
        return "manager"
    return "other"


def footprint(pid):
    """(physical footprint, resident) in bytes, or None."""
    buffer = ctypes.create_string_buffer(512)
    if LIBPROC.proc_pid_rusage(pid, RUSAGE_INFO_V2, buffer) != 0:
        return None
    return struct.unpack_from("<Q", buffer.raw, 72)[0], struct.unpack_from("<Q", buffer.raw, 64)[0]


def descriptors(pid):
    """(descriptors, sockets), or None. struct proc_fdinfo is 8 bytes."""
    size = LIBPROC.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, None, 0)
    if size <= 0:
        return None
    buffer = ctypes.create_string_buffer(size + 8 * 256)
    size = LIBPROC.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, len(buffer))
    if size <= 0:
        return None
    types = [struct.unpack_from("<iI", buffer.raw, 8 * i)[1] for i in range(size // 8)]
    return len(types), sum(1 for t in types if t == PROX_FDTYPE_SOCKET)


def threads(pid):
    """pti_threadnum of struct proc_taskinfo (96 bytes), or None."""
    buffer = ctypes.create_string_buffer(96)
    if LIBPROC.proc_pidinfo(pid, PROC_PIDTASKINFO, 0, buffer, 96) != 96:
        return None
    return struct.unpack_from("<i", buffer.raw, 84)[0]


def lsof_listeners(pid_kind):
    counts = {}
    for args in (["-iTCP", "-sTCP:LISTEN"], ["-iUDP"]):
        text = subprocess.run(["lsof", "-nP", *args, "-Fp"], capture_output=True, text=True).stdout
        pids = {int(line[1:]) for line in text.splitlines() if line.startswith("p")}
        for pid in pids & set(pid_kind):
            key = pid_kind[pid] + (".tcp" if args[0] == "-iTCP" else ".udp")
            counts[key] = counts.get(key, 0) + 1
    return counts


def unix_sockets(pid_kind):
    if not pid_kind:
        return {}
    text = subprocess.run(["lsof", "-nP", "-U", "-a", "-p", ",".join(map(str, pid_kind)), "-Fpf"],
                          capture_output=True, text=True).stdout
    counts, pid = {}, None
    for line in text.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        elif line.startswith("f") and pid in pid_kind:
            counts[pid_kind[pid]] = counts.get(pid_kind[pid], 0) + 1
    return counts


def vz_holding_storage(vz_pids, storage):
    root = os.path.realpath(storage) + "/"
    holding = 0
    for pid in vz_pids:
        names = subprocess.run(["lsof", "-Fn", "-p", str(pid)], capture_output=True, text=True).stdout
        holding += any(line[1:].startswith(root) for line in names.splitlines() if line.startswith("n"))
    return holding


# --- files and the database -------------------------------------------------------

def size(path):
    try:
        return os.stat(path).st_size
    except OSError:
        return 0


def allocated(root):
    total = files = 0
    for directory, _, names in os.walk(root):
        for name in names:
            try:
                total += os.lstat(os.path.join(directory, name)).st_blocks * 512
                files += 1
            except OSError:
                pass
    return total, files


def rows(db):
    try:
        database = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
        tables = [r[0] for r in database.execute("SELECT name FROM sqlite_master WHERE type='table'")]
        counts = {t: database.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0] for t in tables}
        pages = database.execute("PRAGMA page_count").fetchone()[0]
        database.close()
        return counts, pages
    except sqlite3.Error as error:
        return {"error": str(error)}, 0


# --- the host ------------------------------------------------------------------------

def run(*args):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def vm_stat():
    text = run("vm_stat")
    page = int(re.search(r"page size of (\d+)", text).group(1)) if "page size of" in text else 16384
    values = {}
    for key, name in (("Pages free", "free"), ("Pages active", "active"), ("Pages inactive", "inactive"),
                      ("Pages speculative", "speculative"), ("Pages wired down", "wired"),
                      ("Pages purgeable", "purgeable"), ("Pages occupied by compressor", "compressed"),
                      ("Swapins", "swapins"), ("Swapouts", "swapouts")):
        found = re.search(rf"^{key}:\s+(\d+)\.", text, re.M)
        if found:
            values[name] = int(found.group(1)) * (page if name not in ("swapins", "swapouts") else 1)
    return values


def host():
    pressure = re.search(r"free percentage: (\d+)%", run("memory_pressure", "-Q"))
    swap = re.search(r"used = ([\d.]+)M", run("sysctl", "-n", "vm.swapusage"))
    battery = run("pmset", "-g", "batt")
    percent = re.search(r"(\d+)%", battery)
    thermal = [line.strip() for line in run("pmset", "-g", "therm").splitlines()
               if line.strip() and "No thermal warning" not in line and "No performance warning" not in line
               and "No CPU power status" not in line]
    lid = re.search(r'"AppleClamshellState" = (Yes|No)', run("ioreg", "-r", "-k", "AppleClamshellState", "-d", "1"))
    return {
        "load": os.getloadavg(),
        "memory": vm_stat(),
        "pressureFreePercent": int(pressure.group(1)) if pressure else None,
        "swapUsedBytes": int(float(swap.group(1)) * (1 << 20)) if swap else None,
        "power": {"ac": "AC Power" in battery, "percent": int(percent.group(1)) if percent else None},
        "thermal": thermal,
        "lid": {"Yes": "closed", "No": "open"}.get(lid.group(1)) if lid else None,
    }


# --- one sample ----------------------------------------------------------------------

RUN_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


def sample(out, minute_counter=0, db_override=None):
    c = config()
    base = baseline(out) if out else {}
    known_vz = set(base.get("vz", []))
    known_zombies = set(base.get("zombies", []))
    every = processes()
    kinds, pid_kind, procs = {}, {}, []
    for p in every:
        if p["state"].startswith("Z"):
            continue
        k = kind(p, known_vz, c.get("storageRoot"))
        if not k:
            continue
        pid_kind[p["pid"]] = k
        entry = kinds.setdefault(k, {"count": 0, "footprintKiB": 0, "residentKiB": 0, "fds": 0, "sockets": 0,
                                     "threads": 0, "fallbacks": 0})
        entry["count"] += 1
        memory, fds, count = footprint(p["pid"]), descriptors(p["pid"]), threads(p["pid"])
        if memory:
            entry["footprintKiB"] += memory[0] // 1024
            entry["residentKiB"] += memory[1] // 1024
        else:
            entry["residentKiB"] += p["rss"]
            entry["footprintKiB"] += p["rss"]
            entry["fallbacks"] += 1
        if fds:
            entry["fds"] += fds[0]
            entry["sockets"] += fds[1]
        else:
            entry["fallbacks"] += 1
        if count is not None:
            entry["threads"] += count
        # Per process (not the Virtualization ones: the bound covers them), so
        # a growing series can be traced to the process that grew.
        if k != "vz":
            run = RUN_ID.search(p["command"])
            procs.append({"pid": p["pid"], "ppid": p["ppid"], "kind": k, "start": p["start"], "run": run.group(0) if run else None,
                          "threads": count, "footprintKiB": memory[0] // 1024 if memory else None,
                          "fds": fds[0] if fds else None})
    state = c["stateRoot"]
    db = db_override or os.path.join(state, "state.sqlite3")
    counts, pages = rows(db)
    data, files = {}, {}
    for part, path in (("storage", c["storageRoot"]), ("state/logs", os.path.join(state, "logs")),
                       ("state/network-diagnostics", os.path.join(state, "network-diagnostics")),
                       ("artifacts", c["artifactRoot"]), ("scratch", c["scratchRoot"]),
                       ("logs", os.path.join(KOALA_ROOT, "logs")),
                       ("cli-transfers", os.path.join(KOALA_ROOT, "cli-transfers"))):
        data[part], files[part] = allocated(path)
    try:
        files["runDirs"] = len(os.listdir(c["runtimeRoot"]))
    except OSError:
        files["runDirs"] = 0
    disk = os.statvfs(c["storageRoot"])
    try:
        stage = json.load(open(os.path.join(out, "stage.json"))) if out else {}
    except (OSError, ValueError):
        stage = {}
    record = {
        "time": time.time(),
        "stage": stage.get("stage"), "minute": stage.get("minute"),
        "kinds": kinds,
        "procs": procs,
        "zombies": sum(1 for p in every if p["state"].startswith("Z") and f"{p['pid']} {p['start']}" not in known_zombies),
        "listeners": lsof_listeners(pid_kind),
        "db": {"bytes": size(db), "walBytes": size(db + "-wal"), "pages": pages,
               "rows": sum(v for v in counts.values() if isinstance(v, int)), "tables": counts},
        "data": data,
        "files": files,
        "managerLogBytes": size(os.path.join(KOALA_ROOT, "logs", "manager.log")),
        "freeBytes": disk.f_bavail * disk.f_frsize,
        **host(),
    }
    if minute_counter % 15 == 0:
        record["unixSockets"] = unix_sockets(pid_kind)
    if minute_counter % 10 == 0:
        record["vzHoldingStorage"] = vz_holding_storage([p for p, k in pid_kind.items() if k == "vz"], c["storageRoot"])
    return record


def main():
    args = sys.argv[1:]
    if args and args[0] == "--once":
        out = args[1] if len(args) > 1 and not args[1].startswith("--") else ""
        db = args[args.index("--db") + 1] if "--db" in args else None
        print(json.dumps(sample(out, 0, db), sort_keys=True))
        return
    out = args[0]
    interval = float(args[1]) if len(args) > 1 else 60
    path, stop = os.path.join(out, "telemetry.jsonl"), os.path.join(out, "sampler.stop")
    counter = 0
    while not os.path.exists(stop):
        started = time.time()
        try:
            record = sample(out, counter)
        except Exception as error:  # a sample that fails is recorded, never fatal
            record = {"time": time.time(), "error": repr(error)}
        with open(path, "a") as handle:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
        counter += 1
        # Sleep in short steps, so a stop request ends the sampler at once.
        until = started + interval
        while time.time() < until and not os.path.exists(stop):
            time.sleep(min(1.0, max(0.0, until - time.time())))


if __name__ == "__main__":
    main()
