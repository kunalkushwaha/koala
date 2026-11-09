#!/usr/bin/env python3
"""S04B (#256): the endurance campaign on this Mac, against the user's
installed Koala (the release built from main), with the real CLI. Ported
from l16_driver.py; see docs/tasks/S04B.md, "Adapted for this Mac (#256)".
Phases (the first argument):

  preflight OUT           refuses (exit 2) before anything is installed: the
                          lid closed, on battery, under 60 GB free, a live VM,
                          an s04b- VM or volume, a harness port in use, wakes
                          that don't match the schedule or aren't scheduled;
  baseline OUT            what exists before the run (VMs, volumes,
                          processes, Docker's Virtualization process,
                          listeners, run directories, storage files, CLI
                          transfers): nothing in it is the run's;
  campaign SCHEDULE OUT   the lean and full density stages, the endurance
                          stage with its faults (real sleep and wake), and the
                          final reconciliation;
  logout-prepare OUT      VMs running and a long command, before logout;
  logout-check OUT        after login: the manager, the VMs' states, the
                          command's end, the disks, the inventory again;
  plan SCHEDULE [START]   prints when each step and fault will run, the
                          suggested wake times and the `sudo pmset` commands.

Each phase appends to OUT: ops.jsonl (every workload operation: minute,
stage, kind, target, ok, seconds, detail), checks.jsonl (point checks),
markers.jsonl (a marker before each fault is injected), faults.jsonl (each
fault: kind, minute, start, end, target), and writes stage.json for the
sampler. The validator (validate_s04b.py) decides PASS or FAIL; this driver
only records.

Every VM and volume the harness makes is named s04b-*. Environment:
S04B_KOALA (the CLI, required except for `plan`), S04B_IMAGE (the lean image,
by digest), S04B_WAKES (comma-separated local ISO times of the wakes the user
scheduled), S04B_SKIP_SLEEP=1 (run without sleeps: each is recorded as not
run and the validator fails it), S04B_LEAN_ALT (the other lean bundle),
S04B_PORT_BASE (default 18480), S04B_CONFIG (manager.json).
"""
import datetime
import glob
import hashlib
import json
import math
import os
import re
import signal
import socket
import sqlite3
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

HOME = os.path.expanduser("~")
K = os.environ.get("S04B_KOALA", "koala")
CONFIG_PATH = os.environ.get("S04B_CONFIG") or os.path.join(HOME, "Library/Application Support/Koala/manager.json")
KOALA_ROOT = os.path.dirname(CONFIG_PATH)
VERSIONS = os.path.join(KOALA_ROOT, "versions") + "/"
MANAGER_LOG = os.path.join(KOALA_ROOT, "logs", "manager.log")
CLI_TRANSFERS = os.path.join(KOALA_ROOT, "cli-transfers")
BUNDLES = None  # artifactRoot/bundles/sha256, from the configuration
CONFIG = {}
RUNTIME_ROOT = STATE_DB = STORAGE = ""
IMAGE = os.environ.get("S04B_IMAGE", "docker.io/library/busybox:1.36")
PREFIX = "s04b-"
SERVICES = 8
PORT_BASE = int(os.environ.get("S04B_PORT_BASE", "18480"))
GATEWAY = "192.168.127.1"
MIN_FREE_START, MIN_FREE_RUN = 60e9, 25e9
VZ = "com.apple.Virtualization.VirtualMachine"
LOCK = threading.Lock()
OUT = None
STAGE = {"stage": "setup", "minute": 0}
SCHEDULE = {}
BASE = {}


def n(name):
    return PREFIX + name


def load_config():
    global CONFIG, RUNTIME_ROOT, STATE_DB, STORAGE, BUNDLES
    CONFIG = json.load(open(CONFIG_PATH))
    RUNTIME_ROOT = CONFIG["runtimeRoot"]
    STATE_DB = os.path.join(CONFIG["stateRoot"], "state.sqlite3")
    STORAGE = CONFIG["storageRoot"]
    BUNDLES = os.path.join(CONFIG["artifactRoot"], "bundles", "sha256")


# --- records -----------------------------------------------------------------

def append(name, record):
    with LOCK, open(os.path.join(OUT, name), "a") as handle:
        handle.write(json.dumps(record, sort_keys=True) + "\n")


def stage(name, minute=0):
    STAGE.update(stage=name, minute=minute)
    path = os.path.join(OUT, "stage.json")
    with open(path + ".tmp", "w") as handle:
        json.dump({**STAGE, "time": time.time()}, handle)
    os.replace(path + ".tmp", path)


def op(kind, target, ok, seconds, detail=""):
    append("ops.jsonl", {"time": time.time(), "stage": STAGE["stage"], "minute": STAGE["minute"],
                         "kind": kind, "target": target, "ok": bool(ok), "seconds": round(seconds, 3),
                         "detail": str(detail)[-600:]})
    if not ok:
        snapshot(kind, target, detail)
    return ok


SNAPSHOTS = {}
SNAPSHOTS_PER_TARGET = 3


def snapshot(kind, target, detail):
    """L16 (#279): what the host knows about a VM when an operation on it
    fails, while its run directory still exists. The first few failures per
    target, to failures/."""
    with LOCK:
        count = SNAPSHOTS.get(target, 0)
        if count >= SNAPSHOTS_PER_TARGET:
            return
        SNAPSHOTS[target] = count + 1
    record = {"time": time.time(), "stage": STAGE["stage"], "minute": STAGE["minute"],
              "kind": kind, "target": target, "detail": str(detail)[-2000:]}
    try:
        vm = view(target)
        record["inspect"] = vm
        database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=30)

        def rows(query, *args):
            cursor = database.execute(query, args)
            names = [c[0] for c in cursor.description]
            return [dict(zip(names, r)) for r in cursor]
        vm_ids = [r["id"] for r in rows("SELECT id FROM vms WHERE name = ? AND deleted_at IS NULL", target)]
        vm_id = vm_ids[0] if vm_ids else vm.get("id", "")
        runs = rows("SELECT * FROM runs WHERE vm_id = ? ORDER BY rowid DESC LIMIT 3", vm_id)
        record["runs"] = runs
        record["operations"] = rows("SELECT * FROM operations WHERE vm_id = ? ORDER BY rowid DESC LIMIT 20", vm_id)
        run_ids = [r["id"] for r in runs]
        marks = ",".join("?" * len(run_ids)) or "''"
        record["executions"] = rows(f"SELECT * FROM executions WHERE run_id IN ({marks}) ORDER BY rowid DESC LIMIT 20", *run_ids)
        record["workerEvents"] = rows(f"SELECT * FROM worker_events WHERE run_id IN ({marks}) ORDER BY rowid DESC LIMIT 40", *run_ids)
        database.close()
        record["runDirectories"] = {}
        for run_id in run_ids:
            directory = os.path.join(RUNTIME_ROOT, run_id)
            if not os.path.isdir(directory):
                record["runDirectories"][run_id] = None
                continue
            files = {}
            for name in sorted(os.listdir(directory)):
                path = os.path.join(directory, name)
                # Not bootstrap.json or reconnect.secret: they hold the run's secrets.
                if name in ("plan.json", "process.json", "events.jsonl", "console.log", "serial.log",
                            "worker.stderr") and os.path.isfile(path):
                    with open(path, "rb") as handle:
                        handle.seek(max(0, os.path.getsize(path) - 30000))
                        files[name] = handle.read().decode(errors="replace")
                else:
                    files[name] = None
            record["runDirectories"][run_id] = files
        record["managerLog"] = log_tail(20000)
        record["processes"] = [{k: p[k] for k in ("pid", "ppid", "state", "command")} for p in processes()
                               if koala_kind(p)]
    except Exception as error:  # evidence only: never stop the campaign
        record["snapshotError"] = repr(error)
    directory = os.path.join(OUT, "failures")
    os.makedirs(directory, exist_ok=True)
    name = f"{target or 'none'}-m{STAGE['minute']}-{count + 1}.json".replace("/", "_")
    with open(os.path.join(directory, name), "w") as handle:
        json.dump(record, handle, indent=1, sort_keys=True, default=str)


def check(label, ok, detail=""):
    append("checks.jsonl", {"time": time.time(), "stage": STAGE["stage"], "minute": STAGE["minute"],
                            "label": label, "ok": bool(ok), "detail": str(detail)[-800:]})
    return ok


# --- the CLI and the host ------------------------------------------------------

def koala(*args, timeout=300):
    started = time.time()
    try:
        done = subprocess.run([K, *args], capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
        return done.returncode, done.stdout, done.stderr, time.time() - started
    except subprocess.TimeoutExpired as error:
        return -1, "", f"timed out after {timeout} s: {error}", time.time() - started


def timed(kind, target, *args, timeout=300, expect=None):
    """One CLI operation, recorded. `expect(stdout)` adds a content check."""
    code, out, err, seconds = koala(*args, timeout=timeout)
    ok = code == 0 and (expect is None or expect(out))
    op(kind, target, ok, seconds, "" if ok else f"exit {code}: {out[-300:]} {err[-300:]}")
    if not ok and args and args[0] == "exec":
        sample_worker(target, kind)
    return ok, out, err


SAMPLED = set()


def sample_worker(name, why):
    """#423: the first failed exec on a VM samples its worker's stacks
    (`sample`, 3 s; no root needed for the user's own process) into
    OUT/samples/, so a hung worker can be diagnosed. Once per VM."""
    if name in SAMPLED:
        return
    SAMPLED.add(name)
    try:
        database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=30)
        runs = [r for (r,) in database.execute(
            "SELECT r.id FROM runs r JOIN vms v ON v.id = r.vm_id "
            "WHERE v.name = ? AND v.deleted_at IS NULL AND r.termination_confirmed_at IS NULL", (name,))]
        database.close()
    except sqlite3.Error:
        runs = []
    directory = os.path.join(OUT, "samples")
    os.makedirs(directory, exist_ok=True)
    for run_id in runs:
        for p in run_workers(run_id):
            path = os.path.join(directory, f"{name}-{STAGE['stage']}-{STAGE['minute']}-worker-{p['pid']}.txt")
            run("sample", str(p["pid"]), "3", "-file", path, timeout=60)
            append("samples.jsonl", {"time": time.time(), "vm": name, "why": why, "run": run_id,
                                     "pid": p["pid"], "file": os.path.basename(path), "written": os.path.exists(path)})


def run(*args, timeout=60):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def processes():
    """Every process: pid, ppid, stat, start (lstart), command."""
    found = []
    for line in run("ps", "-axo", "pid=,ppid=,stat=,lstart=,command=").splitlines():
        parts = line.split(None, 8)
        if len(parts) < 8 or int(parts[0]) == os.getpid():
            continue
        found.append({"pid": int(parts[0]), "ppid": int(parts[1]), "state": parts[2],
                      "start": " ".join(parts[3:8]), "command": parts[8] if len(parts) > 8 else ""})
    return found


def identity(p):
    return f"{p['pid']} {p['start']}"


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


def koala_kind(p):
    """As s04b_sampler.kind: a Virtualization process is Koala's only when it
    wasn't running at setup (Docker Desktop runs one too) and isn't another
    app's (foreign_vz)."""
    command = p["command"]
    if VZ in command:
        return None if identity(p) in set(BASE.get("vz", [])) or foreign_vz(p, STORAGE) else "vz"
    if command.startswith(K + " "):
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


def of_kind(*kinds, every=None):
    return [p for p in (every if every is not None else processes())
            if not p["state"].startswith("Z") and koala_kind(p) in kinds]


def koala_processes():
    """Every VM-side process: workers, network helpers, Virtualization
    processes, extractors and transfer helpers (the broker is the manager's)."""
    return of_kind("worker", "net", "vz", "extractor", "transfer")


def manager_pid():
    managers = of_kind("manager")
    return managers[0]["pid"] if managers else 0


def answers():
    return koala("list", "--json", timeout=20)[0] == 0


def manager_up(seconds=180):
    """The manager answers, started with `koala system start` if it doesn't."""
    if answers():
        return True
    koala("system", "start", "--timeout", "120", timeout=180)
    return bool(wait(answers, seconds, 1.0))


def view(vm):
    code, out, _, _ = koala("inspect", vm, "--json", timeout=60)
    try:
        body = json.loads(out)
    except ValueError:
        return {}
    return body.get("vm", body) if isinstance(body, dict) else {}


def listing():
    code, out, _, _ = koala("list", "--json", timeout=60)
    try:
        body = json.loads(out)
    except ValueError:
        return []
    items = body.get("items", []) if isinstance(body, dict) else []
    return [v for v in items if isinstance(v, dict)]


def states():
    return {v.get("name"): v.get("observedState") for v in listing()}


def volumes():
    code, out, _, _ = koala("volume", "list", "--json", timeout=60)
    try:
        return [v.get("name") for v in json.loads(out).get("items", [])]
    except (ValueError, AttributeError):
        return []


def http(port, timeout=5):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
            s.sendall(b"GET / HTTP/1.0\r\n\r\n")
            data = b""
            while chunk := s.recv(65536):
                data += chunk
        return data.decode(errors="replace")
    except OSError as error:
        return f"error: {error}"


def listening(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            return True
    except OSError:
        return False


def remove(name, timeout=300):
    """stop (if needed), then rm: rm takes only a stopped VM."""
    started = time.time()
    koala("stop", name, "--wait", "--timeout", str(timeout), timeout=timeout + 60)
    code, out, err, _ = koala("rm", name, "--wait", "--timeout", str(timeout), timeout=timeout + 60)
    return code, out, err, time.time() - started


def wait(predicate, seconds, step=1.0):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return predicate()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def free_bytes():
    disk = os.statvfs(STORAGE)
    return disk.f_bavail * disk.f_frsize


class LowDisk(Exception):
    pass


def guard_disk():
    """The run stops (FAIL) before it can fill the user's disk."""
    free = free_bytes()
    if free < MIN_FREE_RUN:
        check("disk: free space stays above 25 GB", False, f"{free / 1e9:.1f} GB free")
        raise LowDisk()


def log_size():
    try:
        return os.path.getsize(MANAGER_LOG)
    except OSError:
        return 0


def log_since(offset):
    """manager.log's lines written since `offset` (bytes)."""
    try:
        with open(MANAGER_LOG, "rb") as handle:
            handle.seek(offset if offset <= os.path.getsize(MANAGER_LOG) else 0)
            return handle.read().decode(errors="replace")
    except OSError:
        return ""


def log_tail(characters):
    try:
        with open(MANAGER_LOG, "rb") as handle:
            handle.seek(max(0, os.path.getsize(MANAGER_LOG) - characters))
            return handle.read().decode(errors="replace")
    except OSError:
        return ""


def lid():
    found = re.search(r'"AppleClamshellState" = (Yes|No)', run("ioreg", "-r", "-k", "AppleClamshellState", "-d", "1"))
    return {"Yes": "closed", "No": "open"}.get(found.group(1)) if found else None


def on_ac():
    return "AC Power" in run("pmset", "-g", "batt")


PMSET_LINE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}) (Sleep|Wake|DarkWake)(?= *\t)")


def pmset_events(since):
    """The Sleep, Wake and DarkWake lines of `pmset -g log` from `since`."""
    events = []
    for line in run("pmset", "-g", "log", timeout=120).splitlines():
        found = PMSET_LINE.match(line)
        if found:
            at = datetime.datetime.strptime(found.group(1), "%Y-%m-%d %H:%M:%S %z").timestamp()
            if at >= since - 1:
                events.append({"time": at, "kind": found.group(2), "line": line.strip()[:240]})
    return events


OPEN_ROWS = ("liveRuns", "liveLeases", "liveReservations", "openCleanup", "openOperations")


def store():
    """The ownership rows, read-only."""
    database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=30)
    rows = lambda q: [list(r) for r in database.execute(q)]
    snapshot = {
        "integrity": [r[0] for r in database.execute("PRAGMA integrity_check")],
        "foreignKeys": rows("PRAGMA foreign_key_check"),
        "liveRuns": rows("SELECT id, vm_id FROM runs WHERE termination_confirmed_at IS NULL"),
        "liveLeases": rows("SELECT run_id FROM leases WHERE released_at IS NULL"),
        "liveReservations": rows("SELECT run_id, kind FROM reservations WHERE released_at IS NULL"),
        "openCleanup": rows("SELECT vm_id, state FROM cleanup_intents WHERE state <> 'done'"),
        "openOperations": rows("SELECT id, kind, state FROM operations WHERE state IN ('pending','running')"),
        "disks": rows("SELECT vm_id, kind, state, relative_path FROM disks WHERE state <> 'deleted'"),
    }
    database.close()
    return snapshot


def vz_owners():
    """{VM name: [pids]} of the Virtualization processes that hold a VM's
    disk under the storage root (lsof); "(none)" for one that holds none."""
    storage = os.path.realpath(STORAGE)
    database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=30)
    disks = [(vm, os.path.join(storage, path)) for vm, path in
             database.execute("SELECT vm_id, relative_path FROM disks WHERE vm_id IS NOT NULL AND state <> 'deleted'")]
    # Names from the store, not `koala list`: the manager-kill check asks
    # while the manager is down.
    names = dict(database.execute("SELECT id, name FROM vms WHERE deleted_at IS NULL"))
    database.close()
    found = {}
    for p in of_kind("vz"):
        files = [line[1:] for line in run("lsof", "-Fn", "-p", str(p["pid"])).splitlines() if line.startswith("n")]
        vms = {vm for vm, path in disks for f in files if f == path or f.startswith(path.rstrip("/") + "/")}
        for vm in vms or {None}:
            found.setdefault(names.get(vm, vm) if vm else "(none)", []).append(p["pid"])
    return found


def run_workers(run_id):
    return [p for p in of_kind("worker") if run_id and run_id in p["command"]]


# --- workloads ----------------------------------------------------------------

def job(kind, target):
    """One disposable job: page cache, logs, or the gateway's resolver. A job
    can't take --no-internet (create only), so the network check asks for an
    AAAA record: the gateway answers that itself, with no host lookup."""
    commands = {
        "cache": "dd if=/dev/urandom of=/tmp/f bs=1M count=64 2>/dev/null && sha256sum /tmp/f && sync && echo cache-ok",
        "logs": "i=0; while [ $i -lt 2000 ]; do echo line-$i; i=$((i+1)); done; echo logs-ok",
        "net": f"nslookup -type=AAAA -timeout=2 -retry=1 example.com {GATEWAY} 2>&1 | head -6; echo net-ok",
    }
    expect = {
        "cache": lambda o: "cache-ok" in o,
        "logs": lambda o: o.count("\nline-") >= 1999 and "logs-ok" in o,
        "net": lambda o: GATEWAY in o and "timed out" not in o and "net-ok" in o,
    }[kind]
    return timed("job." + kind, target, "run", "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
                 "--timeout", "120", "--", "/bin/sh", "-c", commands[kind], timeout=240, expect=expect)[0]


def detached_job(tag):
    """run --detach, then attach: the identifiers kept for the retention check."""
    code, out, err, seconds = koala("--json", "run", "--detach", "--image", IMAGE, "--cpus", "1", "--memory", "256",
                                    "--disk", "1024", "--timeout", "120", "--", "/bin/sh", "-c",
                                    f"sleep 3; echo attach-{tag}", timeout=240)
    try:
        ids = json.loads(out)
    except ValueError:
        ids = {}
    if not op("job.detach", tag, code == 0 and ids.get("executionId"), seconds, f"exit {code}: {out[-200:]} {err[-200:]}"):
        return None
    result = os.path.join(OUT, f"attach-{tag}.json")
    timed("job.attach", tag, "attach", "--no-stdin", "--result-file", result, ids["executionId"],
          timeout=240, expect=lambda o: f"attach-{tag}" in o)
    record = {"tag": tag, "time": time.time(), "minute": STAGE["minute"], **{k: ids.get(k) for k in ("vmId", "executionId", "runId")}}
    append("detached.jsonl", record)
    return record


def service_spec(i):
    return dict(name=n(f"svc{i}"), volume=n(f"vol{i}"), port=PORT_BASE + i)


def create_service(i, seed):
    s = service_spec(i)
    ok, _, _ = timed("svc.create", s["name"], "create", s["name"], "--image", IMAGE, "--mode", "service",
                     "--cpus", "1", "--memory", "256", "--disk", "1024", "--no-internet",
                     "--volume", f"{s['volume']}:/data", "--publish", f"127.0.0.1:{s['port']}:8080",
                     "--wait", "--timeout", "180", "--",
                     "/bin/sh", "-c", "mkdir -p /data/www && exec /bin/busybox httpd -f -p 8080 -h /data/www")
    ok = ok and timed("svc.start", s["name"], "start", s["name"], "--wait", "--timeout", "300", timeout=360)[0]
    if ok and seed:
        token = f"{s['name']}-{os.urandom(6).hex()}"
        ok = timed("svc.seed", s["name"], "exec", s["name"], "--", "/bin/sh", "-c",
                   f"mkdir -p /data/www && echo {token} > /data/www/index.html && "
                   "dd if=/dev/urandom of=/data/seed.bin bs=1M count=1 2>/dev/null && sha256sum /data/seed.bin "
                   "> /data/seed.sha && sync && cat /data/seed.sha", timeout=120)[0]
    return ok


def volume_hash(name):
    """The volume's seed hash, as the guest computes it now, and as recorded."""
    code, out, _, _ = koala("exec", name, "--", "/bin/sh", "-c",
                            "sha256sum /data/seed.bin | cut -d' ' -f1; cut -d' ' -f1 /data/seed.sha; cat /data/www/index.html",
                            timeout=120)
    lines = out.split()
    return code == 0 and len(lines) >= 3 and lines[0] == lines[1], out


def serves(i):
    token = http(PORT_BASE + i)
    return f"{n('svc')}{i}-" in token, token[-120:]


def probe_services(label_prefix="svc.http"):
    for i in range(SERVICES):
        started = time.time()
        ok, detail = serves(i)
        op(label_prefix, n(f"svc{i}"), ok, time.time() - started, detail)


def service_round(i):
    """exec, cp in and back, logs: one service in turn."""
    name = n(f"svc{i}")
    code, out, err, seconds = koala("exec", name, "--", "/bin/busybox", "cat", "/data/www/index.html", timeout=120)
    op("svc.exec", name, code == 0 and f"{name}-" in out, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    execution = re.search(r"execution ([0-9a-f-]{36})", err)
    payload = os.urandom(2 << 20)
    local = os.path.join(OUT, "tmp", f"cp-{name}.bin")
    back = local + ".back"
    open(local, "wb").write(payload)
    ok, _, _ = timed("svc.cp-in", name, "cp", "--replace", local, f"{name}:/tmp/cp.bin", timeout=180)
    if ok:
        if os.path.exists(back):
            os.unlink(back)
        ok, _, _ = timed("svc.cp-out", name, "cp", f"{name}:/tmp/cp.bin", back, timeout=180)
        op("svc.cp-hash", name, ok and os.path.exists(back) and sha(open(back, "rb").read()) == sha(payload), 0)
    if execution:
        timed("svc.logs", name, "logs", name, "--execution", execution.group(1), timeout=120,
              expect=lambda o: f"{name}-" in o)
    else:
        op("svc.logs", name, False, 0, "no execution id from exec")


def replace_service(i):
    name = n(f"svc{i}")
    ok = timed("svc.stop", name, "stop", name, "--wait", "--timeout", "180", timeout=240)[0]
    ok = ok and timed("svc.rm", name, "rm", name, "--wait", "--timeout", "180", timeout=240)[0]
    ok = ok and create_service(i, seed=False)
    if ok:
        same, detail = volume_hash(name)
        op("svc.volume-hash", name, same, 0, detail)
        op("svc.http-after-replace", name, *wait_serves(i))


def wait_serves(i, seconds=60):
    started = time.time()
    ok = wait(lambda: serves(i)[0], seconds)
    return bool(ok), time.time() - started, serves(i)[1]


def environment_ready(name):
    return timed("env.ready", name, "exec", name, "--", "/bin/sh", "-c",
                 "systemctl is-system-running --wait; systemctl is-active docker containerd", timeout=600,
                 expect=lambda o: "running" in o.splitlines()[0] if o else False)[0]


def rootfs_tar():
    """A busybox root for `docker import`, made in a lean VM from the lean
    image (its /bin and any /lib), so it is arm64 Linux and carries no macOS
    extended attributes (W09B3: `docker import` refused com.apple.provenance).
    Copied out of s04b-keep while it runs, once."""
    path = os.path.join(OUT, "tmp", "rootfs.tar")
    if not os.path.exists(path):
        keep = n("keep")
        ok = timed("env.rootfs-make", keep, "exec", keep, "--", "/bin/sh", "-c",
                   "cd / && tar -cf /tmp/rootfs.tar bin $(ls -d lib lib64 2>/dev/null) && ls -l /tmp/rootfs.tar",
                   timeout=120)[0]
        ok and timed("env.rootfs-copy", keep, "cp", f"{keep}:/tmp/rootfs.tar", path, timeout=180)
    return path


def create_environment(name):
    ok = timed("env.create", name, "create", name, "--catalog", "ubuntu-24.04", "--cpus", "2", "--memory", "1024",
               "--disk", "8192", "--no-internet", "--wait", "--timeout", "300", timeout=360)[0]
    ok = ok and timed("env.start", name, "start", name, "--wait", "--timeout", "900", timeout=960)[0]
    ok = ok and environment_ready(name)
    ok = ok and timed("env.cp-rootfs", name, "cp", "--replace", rootfs_tar(), f"{name}:/tmp/rootfs.tar", timeout=300)[0]
    ok = ok and timed("env.import", name, "exec", name, "--", "/bin/sh", "-c",
                      "docker import /tmp/rootfs.tar koala/bb:1 && docker image inspect koala/bb:1 --format '{{.Id}}'",
                      timeout=300)[0]
    return ok and start_ticker(name)


def start_ticker(name):
    return timed("env.ticker", name, "exec", name, "--", "/bin/sh", "-c",
                 "docker rm -f ticker >/dev/null 2>&1; docker run -d --name ticker --network none koala/bb:1 "
                 "/bin/busybox sleep 100000 >/dev/null && docker ps --filter name=ticker --format '{{.Names}}'",
                 timeout=300, expect=lambda o: "ticker" in o)[0]


def docker_echo(name):
    timed("env.docker-run", name, "exec", name, "--", "docker", "run", "--rm", "--network", "none", "koala/bb:1",
          "/bin/busybox", "echo", "docker-ok", timeout=300, expect=lambda o: "docker-ok" in o)


def restart_environment(name):
    ok = timed("env.stop", name, "stop", name, "--wait", "--timeout", "300", timeout=360)[0]
    ok = ok and timed("env.start", name, "start", name, "--wait", "--timeout", "900", timeout=960)[0]
    ok = ok and environment_ready(name)
    ok = ok and timed("env.image-kept", name, "exec", name, "--", "docker", "image", "inspect", "koala/bb:1",
                      "--format", "{{.Id}}", timeout=300)[0]
    return ok and start_ticker(name)


# --- density -------------------------------------------------------------------

def density(kind, count, minutes):
    stage(f"density-{kind}")
    names = [n(f"d{kind[0]}{i}") for i in range(count)]
    control = n("ctl")
    if kind == "lean":
        timed("ctl.create", control, "create", control, "--image", IMAGE, "--mode", "service", "--cpus", "1",
              "--memory", "256", "--disk", "1024", "--no-internet", "--wait", "--timeout", "180", "--",
              "/bin/sh", "-c", "mkdir -p /tmp/w && dd if=/dev/urandom of=/tmp/w/blob bs=1M count=2 2>/dev/null; "
              "exec /bin/busybox httpd -f -p 8080 -h /tmp/w")
        timed("ctl.start", control, "start", control, "--wait", "--timeout", "300", timeout=360)
    create = (lambda v: ["create", v, "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
                         "--no-internet", "--wait", "--timeout", "300"]) if kind == "lean" else \
             (lambda v: ["create", v, "--catalog", "ubuntu-24.04", "--cpus", "2", "--memory", "1024", "--disk", "8192",
                         "--no-internet", "--wait", "--timeout", "300"])
    for name in names:
        timed(f"density.{kind}.create", name, *create(name), timeout=360)
    started = time.time()
    with ThreadPoolExecutor(max_workers=count) as pool:
        results = list(pool.map(lambda v: (v, *koala("start", v, "--wait", "--timeout", "900", timeout=960)), names))
    group = time.time() - started
    admitted = []
    for name, code, out, err, seconds in results:
        refused = code != 0 and re.search(r"admission|not accepting|insufficient|reserve", out + err, re.I)
        op(f"density.{kind}.start", name, code == 0 or bool(refused), seconds,
           "" if code == 0 else f"{'REFUSED ' if refused else ''}exit {code}: {out[-200:]} {err[-200:]}")
        if code == 0:
            admitted.append(name)
    if kind == "full":
        with ThreadPoolExecutor(max_workers=count) as pool:
            list(pool.map(environment_ready, admitted))
    owners = vz_owners()
    check(f"density {kind}: VMs admitted and started", len(admitted) >= min(count, 16 if kind == "lean" else 4),
          json.dumps({"asked": count, "admitted": len(admitted), "groupSeconds": round(group, 1)}))
    check(f"density {kind}: one Virtualization process per started VM",
          all(len(owners.get(v, [])) == 1 for v in admitted), json.dumps({v: owners.get(v) for v in admitted})[:600])
    append("density.jsonl", {"kind": kind, "asked": count, "admitted": len(admitted), "groupSeconds": round(group, 3)})
    begin = time.time()
    for minute in range(minutes):
        stage(f"density-{kind}", minute)
        guard_disk()
        at = begin + 60 * minute
        if time.time() < at:
            time.sleep(at - time.time())
        for name in admitted:
            if kind == "lean":
                timed("density.lean.echo", name, "exec", name, "--", "/bin/busybox", "echo", "ok", timeout=120,
                      expect=lambda o: "ok" in o)
            else:
                timed("density.full.docker-ps", name, "exec", name, "--", "docker", "ps", "-q", timeout=120)
        timed("density.control", control, "exec", control, "--", "/bin/sh", "-c",
              "wget -q -O - http://127.0.0.1:8080/blob | wc -c", timeout=120, expect=lambda o: "2097152" in o)
    stage(f"density-{kind}-teardown")
    started = time.time()
    with ThreadPoolExecutor(max_workers=count) as pool:
        removed = list(pool.map(remove, names))
    teardown = time.time() - started
    for name, (code, out, err, seconds) in zip(names, removed):
        op(f"density.{kind}.rm", name, code == 0 or name not in admitted and "not found" in (out + err).lower(), seconds,
           f"exit {code}: {out[-200:]} {err[-200:]}")
    # A VM whose stop failed is still being reconciled when its rm comes
    # (409, #423). The failure stands; one more stop and rm after the
    # reconcile keeps it from failing every later inventory check as well.
    for name in [name for name, (code, out, err, _) in zip(names, removed)
                 if code != 0 and name in states()]:
        time.sleep(10)
        code, out, err, seconds = remove(name)
        op(f"density.{kind}.rm-retry", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    append("density.jsonl", {"kind": kind, "teardownSeconds": round(teardown, 3)})
    check(f"density {kind}: every VM removed, nothing of theirs left",
          wait(lambda: not [v for v in states() if v in names], 120), json.dumps(states()))
    if kind == "full":
        code, out, err, seconds = remove(control)
        op("density.control-rm", control, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")


# --- faults ---------------------------------------------------------------------

def fault(kind, minute, target=""):
    """The fault's marker is written before it is injected, so a failure
    that isn't this fault's can't be taken for it."""
    record = {"kind": kind, "minute": minute, "start": time.time(), "target": target}
    append("markers.jsonl", {"kind": kind, "minute": minute, "time": record["start"], "target": target})
    stage("fault-" + kind, minute)
    return record


def fault_end(record, target=None):
    record["end"] = time.time()
    if target is not None:
        record["target"] = target
    append("faults.jsonl", record)
    stage("endurance", record["minute"])


def fleet_running(label, names):
    found = wait(lambda: (lambda s: all(s.get(v) == "Running" for v in names) and s)(states()), 120)
    check(label, bool(found), json.dumps(states()))


def no_duplicates(label, fleet):
    """One worker and one Virtualization process per fleet VM; one network
    helper per live VM; at most one broker."""
    owners = vz_owners()
    workers = {v: len(run_workers(view(v).get("currentRunId", ""))) for v in fleet}
    live = [v for v, s in states().items() if s in ("Running", "Degraded") and v not in BASE.get("vms", {})]
    nets, brokers = len(of_kind("net")), len(of_kind("broker"))
    detail = {"workers": workers, "vz": {v: owners.get(v) for v in fleet}, "unowned": owners.get("(none)"),
              "nets": nets, "live": len(live), "brokers": brokers}
    check(label, all(c == 1 for c in workers.values()) and all(len(owners.get(v, [])) == 1 for v in fleet)
          and nets == len(live) and brokers <= 1, json.dumps(detail)[:700])


def wait_rebuilt(record, fleet, label):
    """L16: the restarted manager holds each VM while it rebuilds its network
    (another operation gets 409): wait until every VM is Running and takes a
    command, up to 90 s, and record how long it took."""
    began = time.time()
    rebuilt = wait(lambda: all(view(v).get("observedState") == "Running"
                               and koala("exec", v, "--", "/bin/sh", "-c", "true", timeout=60)[0] == 0
                               for v in fleet), 90)
    record["rebuiltSeconds"] = round(time.time() - began, 1)
    check(label, bool(rebuilt), f"{record['rebuiltSeconds']}s {json.dumps(states())}")


def services_serve(label):
    for i in range(SERVICES):
        ok, took, detail = wait_serves(i, 90)
        check(f"{label}: {n('svc')}{i} serves on its port again", ok, f"{took:.1f}s {detail}")


def real_sleep(minute, wake, fleet):
    """A real sleep: the load paused (this loop runs nothing else), the
    marker written, `pmset sleepnow` at the wake time less 3 minutes, then
    the Mac wakes at the time the user scheduled with `sudo pmset schedule
    wake`. Awake = past the wake time and `pmset -g log` shows a Wake after
    the sleep began. Then as L16's stand-in: the VMs keep running, the
    services answer on the same ports, one worker and Virtualization process
    per VM."""
    record = fault("sleep", minute, "host")
    if wake is None:
        check(f"sleep at minute {minute}: run (not run: S04B_SKIP_SLEEP)", False)
        record["skipped"] = "S04B_SKIP_SLEEP"
        return fault_end(record)
    record["wake"] = datetime.datetime.fromtimestamp(wake).isoformat(timespec="seconds")
    manager = manager_pid()
    offset = log_size()
    if wake - time.time() < 130:
        check(f"sleep at minute {minute}: reached at least 2 minutes before the scheduled wake", False,
              f"{wake - time.time():.0f} s before {record['wake']}")
        record["skipped"] = "too late"
        return fault_end(record)
    if time.time() < wake - 180:
        time.sleep(wake - 180 - time.time())
    record["lidBefore"], record["acBefore"] = lid(), on_ac()
    record["sleepnow"] = time.time()
    try:
        done = subprocess.run(["pmset", "sleepnow"], capture_output=True, text=True, timeout=30)
        record["sleepnowExit"], record["sleepnowOutput"] = done.returncode, (done.stdout + done.stderr)[-300:]
    except (OSError, subprocess.TimeoutExpired) as error:
        record["sleepnowExit"], record["sleepnowOutput"] = -1, repr(error)
    slept = woke = None
    deadline = wake + 15 * 60
    while time.time() < deadline:
        time.sleep(10)
        events = pmset_events(record["sleepnow"])
        slept = next((e for e in events if e["kind"] == "Sleep"), None)
        if not slept and time.time() - record["sleepnow"] > 90:
            break  # the Mac didn't sleep (refused, or an assertion held it)
        woke = next((e for e in events if e["kind"] == "Wake" and slept and e["time"] >= slept["time"]), None)
        if woke and time.time() >= wake:
            break
    record["awake"] = time.time()
    record["pmset"] = [e["line"] for e in pmset_events(record["start"])]
    record["sleptAt"] = slept and slept["time"]
    record["wokeAt"] = woke and woke["time"]
    record["sleepSeconds"] = round(woke["time"] - slept["time"]) if slept and woke else 0
    record["lidAfter"], record["acAfter"] = lid(), on_ac()
    check(f"sleep at minute {minute}: the Mac slept (pmset sleepnow, exit {record['sleepnowExit']})", bool(slept),
          record["sleepnowOutput"])
    check(f"sleep at minute {minute}: it slept at least 2 minutes", record["sleepSeconds"] >= 120,
          f"{record['sleepSeconds']} s")
    check(f"sleep at minute {minute}: the Mac woke by the scheduled wake ({record['wake']})", bool(woke),
          json.dumps(record["pmset"][-6:]))
    check(f"sleep at minute {minute}: the manager kept running (same pid)", manager_pid() == manager and answers(),
          f"before {manager}, after {manager_pid()}")
    fleet_running(f"sleep at minute {minute}: every VM Running after wake", fleet)
    wait_rebuilt(record, fleet, f"sleep at minute {minute}: every VM Running and taking commands again")
    services_serve(f"sleep at minute {minute}")
    no_duplicates(f"sleep at minute {minute}: one worker and Virtualization process per VM, no extra helper", fleet)
    lines = log_since(offset)
    with open(os.path.join(OUT, f"sleep-m{minute}-manager.log"), "w") as handle:
        handle.write(lines)
    record["managerLogLines"] = len(lines.splitlines())
    check(f"sleep at minute {minute}: manager.log records the sleep and the wake",
          "system sleep" in lines and "system wake" in lines, lines[-400:])
    fault_end(record)


def manager_kill(minute, fleet):
    record = fault("manager-kill", minute, "koala-manager")
    pid = manager_pid()
    workers = {p["pid"] for p in of_kind("worker")}
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError as error:
        check("manager kill: the manager was running", False, f"pid {pid}: {error}")
    wait(lambda: pid not in {p["pid"] for p in of_kind("manager")}, 30, 0.2)
    alive = workers & {p["pid"] for p in of_kind("worker")}
    owners = vz_owners()
    check("manager kill: the VMs keep running while it is down (workers and Virtualization processes)",
          alive == workers and all(len(owners.get(v, [])) == 1 for v in fleet),
          json.dumps({"workers": len(workers), "alive": len(alive), "vz": {v: owners.get(v) for v in fleet}})[:500])
    # The LaunchAgent has KeepAlive false: launchd isn't expected to relaunch
    # it. Record which happened.
    relaunched = wait(lambda: manager_pid() not in (0, pid), 30, 1.0)
    record["relaunch"] = "launchd" if relaunched else "system start"
    check("manager kill: the manager comes back", manager_up())
    fleet_running("manager kill: every VM Running", fleet)
    wait_rebuilt(record, fleet, "manager kill: every VM Running and taking commands again")
    services_serve("manager kill")
    no_duplicates("manager kill: one worker and Virtualization process per VM, no extra helper", fleet)
    fault_end(record)


def helper_loss(minute, fleet):
    record = fault("helper-loss", minute)
    before = states()
    sessions = sorted(of_kind("net"), key=lambda p: p["pid"])
    check("helper loss: one network helper per running VM", len(sessions) == len(fleet),
          f"{len(sessions)} helpers, {len(fleet)} VMs")
    victim = sessions[len(sessions) // 2] if sessions else None
    if victim:
        os.kill(victim["pid"], signal.SIGKILL)
    degraded = wait(lambda: [v for v, s in states().items() if s == "Degraded"], 60)
    check("helper loss: exactly one VM shows Degraded", isinstance(degraded, list) and len(degraded) == 1,
          json.dumps({"before": before, "after": states()}))
    target = degraded[0] if degraded else ""
    others = [v for v in fleet if v != target]
    check("helper loss: every other VM stays Running", all(states().get(v) == "Running" for v in others),
          json.dumps(states()))
    if target:
        ok = timed("fault.stop", target, "stop", target, "--wait", "--timeout", "180", timeout=240)[0]
        ok = ok and timed("fault.start", target, "start", target, "--wait", "--timeout", "900", timeout=960)[0]
        check(f"helper loss: {target} stopped and started is Running", ok and states().get(target) == "Running",
              json.dumps(states()))
        if target.startswith(n("svc")):
            ok, took, detail = wait_serves(int(target[len(n("svc")):]), 90)
            check(f"helper loss: {target} serves again", ok, detail)
        else:
            check(f"helper loss: {target} is ready again", environment_ready(target))
    no_duplicates("helper loss: one worker and Virtualization process per VM, no extra helper", fleet)
    fault_end(record, target)


def worker_loss(minute, fleet, i):
    name = n(f"svc{i}")
    record = fault("worker-loss", minute, name)
    run_id = view(name).get("currentRunId", "")
    workers = run_workers(run_id)
    check("worker loss: the service's worker is found", len(workers) == 1,
          json.dumps([w["command"][-160:] for w in workers]))
    for p in workers:
        os.kill(p["pid"], signal.SIGKILL)
    ended = wait(lambda: states().get(name) in ("Failed", "Stopped"), 120)
    v = view(name)
    check(f"worker loss: {name} ends Failed with a reason", ended and v.get("observedState") == "Failed"
          and (v.get("lastFailure") or {}).get("code"), json.dumps({k: v.get(k) for k in ("observedState", "lastFailure")}))
    check("worker loss: nothing of its run is left (worker, Virtualization process)",
          wait(lambda: not run_workers(run_id) and not vz_owners().get(name), 60),
          json.dumps({"workers": len(run_workers(run_id)), "vz": vz_owners().get(name)}))
    others = [x for x in fleet if x != name]
    check("worker loss: every other VM stays Running", all(states().get(x) == "Running" for x in others),
          json.dumps(states()))
    timed("fault.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)
    ok, took, detail = wait_serves(i, 90)
    check(f"worker loss: {name} started again serves, its volume intact", ok and volume_hash(name)[0], detail)
    no_duplicates("worker loss: one worker and Virtualization process per VM, no extra helper", fleet)
    fault_end(record)


def runtime_switch(minute, i, digest, rollback):
    """`runtime update` of a stopped service to the other lean bundle, or
    `--rollback` to the default. A refusal is recorded with the manager's
    code, and the service is started again either way."""
    name = n(f"svc{i}")
    kind = "rollback" if rollback else "update"
    record = fault(kind, minute, name)
    record["bundle"] = digest
    ok = bool(digest)
    if not ok:
        check(f"runtime {kind}: a second lean bundle is installed", False, "none found (S04B_LEAN_ALT)")
    ok = ok and timed("fault.stop", name, "stop", name, "--wait", "--timeout", "180", timeout=240)[0]
    if ok:
        args = ["runtime", "update", name, "--bundle", digest] + (["--rollback"] if rollback else []) + ["--wait"]
        accepted, out, err = timed(f"runtime.{kind}", name, *args, timeout=600)
        code = re.search(r"\b([A-Z][A-Z_]{3,})\b", err + out)
        record["refusal"] = None if accepted else (code.group(1) if code else "") + " " + (err or out).strip()[-300:]
        check(f"runtime {kind}: the manager accepted {digest[:19]} for {name}", accepted,
              f"refused: {record['refusal']}")
    started = timed("fault.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)[0]
    v = view(name)
    check(f"runtime {kind}: {name} runs on the selected bundle", ok and started and digest in json.dumps(v),
          json.dumps(v.get("runtime"))[:300])
    served, took, detail = wait_serves(i, 90)
    check(f"runtime {kind}: {name} serves, its volume intact", served and volume_hash(name)[0], detail)
    fault_end(record)


# --- the plan: sleeps from the wakes, the other faults placed around them --------

def parse_wakes(text):
    wakes = []
    for item in re.split(r"[,\s]+", (text or "").strip()):
        if item:
            wakes.append(datetime.datetime.fromisoformat(item).timestamp())
    return sorted(wakes)


def sleep_windows(wakes, begin, minutes, lead=5):
    """Each wake's sleep: the fault begins `lead` minutes before the wake
    (the load pauses; sleepnow is 3 minutes before the wake, so a late minute
    still has 2 minutes of slack), and its window ends 2 minutes after the
    wake (the after-checks)."""
    windows = []
    for wake in wakes:
        at = (wake - begin) / 60
        start, end = math.floor(at) - lead, math.ceil(at) + 2
        windows.append({"wake": wake, "minute": start, "end": end, "inStage": 1 <= start and end < minutes})
    return windows


def place_faults(faults, windows, minutes, clear, shift, gap=3):
    """The schedule's other faults, in order. One within `clear` minutes
    before a sleep window, or less than `shift` after it, moves to `shift`
    minutes after the window; any fault then `gap` minutes from the previous
    one; one that no longer fits the stage is dropped (placed: null)."""
    placed, used = [], []
    for f in sorted(faults, key=lambda f: f["at"]):
        m, reasons = f["at"], []
        for _ in range(100):
            moved = False
            for w in windows:
                if w["minute"] - clear <= m < w["end"] + shift:
                    reasons.append(f"sleep window {w['minute']}-{w['end']}")
                    m, moved = w["end"] + shift, True
            if any(abs(m - u) < gap for u in used):
                m, moved = max(u for u in used if abs(m - u) < gap) + gap, True
                reasons.append("after the previous fault")
            if not moved:
                break
        fits = m < minutes - 2
        if fits:
            used.append(m)
        placed.append({**f, "placed": m if fits else None, "shifted": sorted(set(reasons)) or None})
    return placed


def plan_for(schedule, begin, wakes):
    plan = schedule["endurance"]
    minutes = plan["minutes"]
    windows = sleep_windows(wakes, begin, minutes, plan.get("sleepLeadMinutes", 5))
    others = [f for f in plan["faults"] if f["kind"] != "sleep"]
    placed = place_faults(others, windows, minutes, plan.get("sleepClearMinutes", 20), plan.get("sleepShiftMinutes", 10))
    return {"begin": begin, "minutes": minutes, "sleeps": windows, "faults": placed,
            "sleepsScheduled": len([f for f in plan["faults"] if f["kind"] == "sleep"])}


def print_plan(schedule_path, start_text):
    """`test-s04b.sh --plan`: when each stage and fault would run if the run
    started at START (local), the wake times to schedule, and the commands."""
    schedule = json.load(open(schedule_path))
    estimate = schedule.get("planEstimates", {})
    start = datetime.datetime.fromisoformat(start_text) if start_text else datetime.datetime.now().replace(microsecond=0)
    t = start.timestamp()
    rows = [("setup", t)]
    t += 60 * estimate.get("setupMinutes", 15)
    for kind in ("lean", "full"):
        rows.append((f"density {kind}: {schedule[kind]['count']} VMs, {schedule[kind]['minutes']} min", t))
        t += 60 * (schedule[kind]["minutes"] + estimate.get(f"{kind}OverheadMinutes", 10))
    rows.append(("endurance setup: keep, 8 services, 2 environments", t))
    t += 60 * estimate.get("fleetMinutes", 10)
    begin = t
    nominal = [f for f in schedule["endurance"]["faults"] if f["kind"] == "sleep"]
    given = parse_wakes(os.environ.get("S04B_WAKES", ""))
    wakes = given or [math.ceil((begin + 60 * f["at"] + 180) / 60) * 60 for f in nominal]
    plan = plan_for(schedule, begin, wakes)
    minutes = plan["minutes"]
    rows.append((f"endurance minute 0 ({minutes} min)", begin))
    for w in plan["sleeps"]:
        rows.append((f"  minute {w['minute']}: sleep fault begins, the load pauses"
                     + ("" if w["inStage"] else "  OUTSIDE THE STAGE"), begin + 60 * w["minute"]))
        rows.append(("  pmset sleepnow", w["wake"] - 180))
        rows.append(("  scheduled wake", w["wake"]))
    for f in plan["faults"]:
        what = f["kind"] + (f" s04b-svc{f['service']}" if "service" in f else "")
        if f["placed"] is None:
            rows.append((f"  {what}: DROPPED (no room after the sleeps; schedule minute {f['at']})", begin + 60 * f["at"]))
        else:
            note = f" (moved from {f['at']}: {', '.join(f['shifted'])})" if f["shifted"] else ""
            rows.append((f"  minute {f['placed']}: {what}{note}", begin + 60 * f["placed"]))
    end = begin + 60 * minutes
    rows.append(("final reconciliation (and the retention wait: logs of the first hour expire)", end))
    rows.append(("estimated end", end + 60 * max(15, 75 - minutes)))
    rows.sort(key=lambda r: r[1])
    fmt = "%Y-%m-%d %H:%M"
    print(f"{'LOCAL TIME':16}  STEP")
    for label, at in rows:
        print(f"{datetime.datetime.fromtimestamp(at).strftime(fmt):16}  {label}")
    print()
    print(f"Estimates: setup {estimate.get('setupMinutes', 15)} min; density overheads "
          f"{estimate.get('leanOverheadMinutes', 10)} (lean) and {estimate.get('fullOverheadMinutes', 10)} (full) min;")
    print(f"the fleet {estimate.get('fleetMinutes', 10)} min. A run that reaches the endurance stage early")
    print("holds, the fleet running, so the first wake falls at its minute; a late run places each sleep")
    print("from its wake time, which must still fall inside the endurance stage.")
    if len(wakes) != plan["sleepsScheduled"]:
        print(f"The schedule has {plan['sleepsScheduled']} sleeps; S04B_WAKES gives {len(wakes)}.")
    print()
    print("Before the run, schedule the wakes, then check them with `pmset -g sched`:")
    for wake in wakes:
        print(f'  sudo pmset schedule wake "{datetime.datetime.fromtimestamp(wake).strftime("%m/%d/%y %H:%M:%S")}"')
    print("Then start the run with:")
    stamps = ",".join(datetime.datetime.fromtimestamp(w).isoformat(timespec="seconds") for w in wakes)
    shown = "scripts/fixtures/" + os.path.basename(schedule_path) if "/scripts/fixtures/" in schedule_path else schedule_path
    print(f"  S04B_WAKES={stamps} S04B_BUILD=BUILD \\")
    print(f"    scripts/test-s04b.sh {shown}")


# --- the campaign ------------------------------------------------------------------

def lean_digests():
    """The default lean bundle (manager.json) and the other one: S04B_LEAN_ALT,
    or the bundle store's other `profileFamily: lean` bundle."""
    default = (CONFIG.get("defaultRuntimeDigests") or {}).get("lean", "")
    alt = os.environ.get("S04B_LEAN_ALT", "")
    found = []
    for path in sorted(glob.glob(os.path.join(BUNDLES, "*", "manifest.json"))):
        try:
            manifest = json.load(open(path))
        except (OSError, ValueError):
            continue
        if manifest.get("profileFamily") == "lean":
            found.append(manifest.get("runtimeDigest") or "sha256:" + os.path.basename(os.path.dirname(path)))
    if not alt:
        others = [d for d in found if d != default]
        alt = others[0] if len(others) == 1 else (others[0] if others else "")
    return {"default": default, "alt": alt, "leanBundles": found}


def hold_for_wake(plan, wakes, fleet, skip):
    """The wakes were scheduled from the plan's estimates. A run that reaches
    the endurance stage early holds here, the fleet running, so the first
    wake falls at its schedule minute (the sleep's minute + 3), as the plan
    printed it. A late run doesn't hold; the plan check then says whether
    each wake still falls inside the stage."""
    nominal = sorted(f["at"] for f in plan["faults"] if f["kind"] == "sleep")
    if skip or not wakes or not nominal:
        return
    aligned = wakes[0] - 60 * (nominal[0] + 3)
    if aligned - time.time() < 1:
        return
    stage("endurance-hold")
    append("schedule.jsonl", {"stage": "endurance-hold", "begin": time.time(), "until": aligned,
                              "seconds": round(aligned - time.time())})
    while time.time() < aligned:
        guard_disk()
        time.sleep(max(0, min(60, aligned - time.time())))
    fleet_running("endurance: the fleet is Running after the hold for the first wake", fleet)


def endurance(schedule, digests, wakes):
    plan = schedule["endurance"]
    minutes = plan["minutes"]
    stage("endurance-setup")
    keep = n("keep")
    # keep: a stopped lean VM whose disk must keep its bytes to the end.
    timed("keep.create", keep, "create", keep, "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
          "--no-internet", "--wait", "--timeout", "180")
    timed("keep.start", keep, "start", keep, "--wait", "--timeout", "300", timeout=360)
    ok, out, _ = timed("keep.write", keep, "exec", keep, "--", "/bin/sh", "-c",
                       "dd if=/dev/urandom of=/keep.bin bs=1M count=4 2>/dev/null && sync && sha256sum /keep.bin")
    append("fixtures.jsonl", {"name": "keep", "sha256": out.split()[0] if ok and out else ""})
    rootfs_tar()
    timed("keep.stop", keep, "stop", keep, "--wait", "--timeout", "180", timeout=240)
    for i in range(SERVICES):
        timed("volume.create", n(f"vol{i}"), "volume", "create", n(f"vol{i}"), "--size", "256MiB", "--wait",
              "--timeout", "120")
        create_service(i, seed=True)
    for name in (n("env0"), n("env1")):
        create_environment(name)
    fleet = [n(f"svc{i}") for i in range(SERVICES)] + [n("env0"), n("env1")]
    check("endurance: the fleet is Running", all(states().get(v) == "Running" for v in fleet), json.dumps(states()))
    skip = os.environ.get("S04B_SKIP_SLEEP") == "1"
    hold_for_wake(plan, wakes, fleet, skip)
    begin = time.time()
    if skip:
        # Each sleep still has its window (the other faults keep clear of it)
        # and its record, marked not run: the validator fails it.
        wakes = [begin + 60 * (f["at"] + 3) for f in plan["faults"] if f["kind"] == "sleep"]
    placed = plan_for(schedule, begin, wakes)
    with open(os.path.join(OUT, "plan.json"), "w") as handle:
        json.dump(placed, handle, indent=1)
    for w in placed["sleeps"]:
        check(f"plan: the sleep for the wake at {datetime.datetime.fromtimestamp(w['wake']).isoformat(timespec='seconds')} "
              f"falls inside the endurance stage (minute {w['minute']})", w["inStage"])
    if len(wakes) != placed["sleepsScheduled"]:
        check(f"plan: one wake per scheduled sleep ({len(wakes)} of {placed['sleepsScheduled']})", False)
    for f in placed["faults"]:
        if f["placed"] is None:
            check(f"plan: {f['kind']} (schedule minute {f['at']}) has room in the stage", False)
    faults = {f["placed"]: f for f in placed["faults"] if f["placed"] is not None}
    sleeps = {w["minute"]: w for w in placed["sleeps"] if w["inStage"]}
    pinned = {}
    jobs = ("cache", "logs", "net")
    append("schedule.jsonl", {"stage": "endurance", "begin": begin, "minutes": minutes})
    for minute in range(minutes):
        stage("endurance", minute)
        guard_disk()
        at = begin + 60 * minute
        late = time.time() - at
        if late < 0:
            time.sleep(-late)
        append("ticks.jsonl", {"minute": minute, "time": time.time(), "late": round(max(late, 0), 1)})
        if minute in sleeps:
            real_sleep(minute, None if skip else sleeps[minute]["wake"], fleet)
        f = faults.get(minute)
        if f:
            if f["kind"] == "manager-kill":
                manager_kill(minute, fleet)
            elif f["kind"] == "helper-loss":
                helper_loss(minute, fleet)
            elif f["kind"] == "worker-loss":
                worker_loss(minute, fleet, f["service"])
            elif f["kind"] == "update":
                runtime_switch(minute, f["service"], digests["alt"], rollback=False)
                pinned[f["service"]] = True
            elif f["kind"] == "rollback":
                runtime_switch(minute, f["service"], digests["default"], rollback=True)
                pinned.pop(f["service"], None)
        job(jobs[minute % len(jobs)], f"m{minute}")
        probe_services()
        service_round(minute % SERVICES)
        if minute % plan["statsEvery"] == 0:
            timed("stats", "all", "stats", "--json", timeout=120)
            for name in (n("env0"), n("env1")):
                docker_echo(name)
        if minute % plan["attachEvery"] == 0 or minute == minutes - 1:
            detached_job(f"m{minute}")
        if minute % plan["replaceEvery"] == plan["replaceEvery"] // 2:
            i = (minute // plan["replaceEvery"]) % SERVICES
            if i in pinned:
                i = (i + 1) % SERVICES
            replace_service(i)
        if minute % plan["fullRestartEvery"] == plan["fullRestartEvery"] // 2:
            restart_environment(n(f"env{(minute // plan['fullRestartEvery']) % 2}"))
    append("schedule.jsonl", {"stage": "endurance", "end": time.time()})
    return fleet


def reconcile(fleet):
    stage("final")
    for name in fleet:
        timed("final.stop", name, "stop", name, "--wait", "--timeout", "300", timeout=360)
        timed("final.rm", name, "rm", name, "--wait", "--timeout", "300", timeout=360)
    expected = {r["name"]: r["sha256"] for r in map(json.loads, open(os.path.join(OUT, "fixtures.jsonl")))}
    keep = n("keep")
    timed("final.keep-start", keep, "start", keep, "--wait", "--timeout", "300", timeout=360)
    code, out, _, _ = koala("exec", keep, "--", "/bin/sh", "-c", "sha256sum /keep.bin", timeout=120)
    check("final: keep's disk kept its bytes", code == 0 and expected.get("keep") and out.split()[0] == expected["keep"],
          f"{out[:100]} expected {expected.get('keep')}")
    timed("final.keep-stop", keep, "stop", keep, "--wait", "--timeout", "180", timeout=240)
    for i in range(SERVICES):
        name = n(f"vchk{i}")
        timed("final.vchk-create", name, "create", name, "--image", IMAGE, "--cpus", "1", "--memory", "256",
              "--disk", "1024", "--no-internet", "--volume", f"{n('vol')}{i}:/data", "--wait", "--timeout", "180")
        timed("final.vchk-start", name, "start", name, "--wait", "--timeout", "300", timeout=360)
        same, detail = volume_hash(name)
        check(f"final: {n('vol')}{i} kept its bytes", same, detail)
        code, out, err, seconds = remove(name)
        op("final.vchk-rm", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    # Retention: the first detached job's logs are past completedRetentionHours
    # (1 h); the manager prunes about once a minute. A short run waits for it.
    records = [json.loads(line) for line in open(os.path.join(OUT, "detached.jsonl"))] \
        if os.path.exists(os.path.join(OUT, "detached.jsonl")) else []
    if not records:
        check("final: detached jobs ran (for the retention check)", False)
    elif SCHEDULE.get("retention", True):
        due = records[0]["time"] + 3600 + 150
        if time.time() < due:
            stage("final-retention-wait")
            time.sleep(due - time.time())
            stage("final")
    for label, record, gone in ((("the first hour's job", records[0], True), ("the last job", records[-1], False))
                                if records and SCHEDULE.get("retention", True) else ()):
        code, out, err, _ = koala("logs", record["vmId"], "--execution", record["executionId"], "--run", record["runId"],
                                  timeout=120)
        text = out + err
        if gone:
            check(f"final: {label}'s logs expired through retention", code != 0 and
                  re.search(r"RETENTION_EXPIRED|410|expired", text, re.I), f"exit {code}: {text[-300:]}")
        else:
            check(f"final: {label}'s logs are still there", code == 0 and f"attach-{record['tag']}" in text,
                  f"exit {code}: {text[-300:]}")
    inventory("final", kept=[keep] + [n(f"vol{i}") for i in range(SERVICES)])
    # Then the fixtures go too, through the CLI: nothing of the run is left.
    stage("final-cleanup")
    code, out, err, seconds = remove(keep)
    op("final.keep-rm", keep, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    for i in range(SERVICES):
        timed("final.volume-rm", n(f"vol{i}"), "volume", "rm", n(f"vol{i}"), "--wait", "--timeout", "120")
    inventory("after cleanup", kept=[])


def inventory(label, kept):
    """The final inventory, against the setup baseline: processes, run
    directories, the database, listeners, storage files, CLI transfers, and
    the run's VMs and volumes (only `kept` may remain)."""
    left = wait(lambda: not koala_processes(), 60) or koala_processes()
    check(f"{label}: no worker, network helper, Virtualization process, extractor or transfer helper left",
          left is True, json.dumps([p["command"][-160:] for p in koala_processes()]))
    every = processes()
    brokers = [p for p in of_kind("broker", every=every)]
    manager = manager_pid()
    check(f"{label}: at most one broker, the manager's", len(brokers) <= 1 and all(b["ppid"] == manager for b in brokers),
          json.dumps([(b["pid"], b["ppid"]) for b in brokers]))
    zombies = [p for p in every if p["state"].startswith("Z") and identity(p) not in set(BASE.get("zombies", []))]
    check(f"{label}: no zombie", not zombies, json.dumps(zombies)[:300])
    runs = [d for d in glob.glob(os.path.join(RUNTIME_ROOT, "*")) if os.path.basename(d) not in BASE.get("runDirs", [])]
    contents = {d: sorted(os.listdir(d))[:8] for d in runs[:5] if os.path.isdir(d)}
    append("final.jsonl", {"label": label, "leftover": "run directory", "count": len(runs), "sample": contents})
    check(f"{label}: no run directory left", not runs, f"{len(runs)} left, e.g. {json.dumps(contents)[:400]}")
    transfers = [t for t in os.listdir(CLI_TRANSFERS) if t not in BASE.get("cliTransfers", [])] \
        if os.path.isdir(CLI_TRANSFERS) else []
    check(f"{label}: no CLI transfer record left", not transfers, json.dumps(transfers[:10]))
    snapshot = store()
    check(f"{label}: the database is sound", snapshot["integrity"] == ["ok"] and not snapshot["foreignKeys"],
          json.dumps(snapshot["integrity"] + snapshot["foreignKeys"]))
    # Rows open before the run (the user's own, or left by an older build)
    # are recorded, not counted against the run.
    before = BASE.get("storeOpen", {})
    for key in OPEN_ROWS:
        new = [r for r in snapshot[key] if r not in before.get(key, [])]
        old = [r for r in snapshot[key] if r in before.get(key, [])]
        if old:
            append("final.jsonl", {"label": label, "openBeforeTheRun": key, "rows": old})
        check(f"{label}: no {key} but those open before the run ({len(old)})", not new, json.dumps(new)[:300])
    pids = {p["pid"] for p in every if koala_kind(p) and koala_kind(p) != "cli"}
    mine = [line for args in (["-iTCP", "-sTCP:LISTEN"], ["-iUDP"])
            for line in run("lsof", "-nP", *args).splitlines()[1:]
            if len(line.split()) > 1 and line.split()[1].isdigit() and int(line.split()[1]) in pids]
    check(f"{label}: no TCP or UDP listener of Koala's", not mine, "\n".join(mine)[:600])
    disks = [d[3] for d in snapshot["disks"]]
    files = []
    for directory, _, names in os.walk(STORAGE):
        files += [os.path.relpath(os.path.join(directory, x), STORAGE) for x in names]
    new = [f for f in files if f not in set(BASE.get("storageFiles", []))]
    orphans = [f for f in new if not any(f == d or f.startswith(d.rstrip("/") + "/") for d in disks)
               and not f.endswith((".lock", ".json")) and "template" not in f]
    append("final.jsonl", {"label": label, "disks": snapshot["disks"], "newFiles": new, "orphans": orphans})
    check(f"{label}: no storage file without its disk", not orphans, json.dumps(orphans)[:400])
    vms = [v for v in states() if v not in BASE.get("vms", {})]
    vols = [v for v in volumes() if v not in BASE.get("volumes", [])]
    check(f"{label}: no VM or volume of the run's left but {', '.join(kept) or 'none'}",
          sorted(vms + vols) == sorted(k for k in kept if k in vms + vols) and all(k in vms + vols for k in kept),
          json.dumps({"vms": vms, "volumes": vols}))
    check(f"{label}: the user's VMs and volumes are as they were",
          {v: s for v, s in states().items() if v in BASE.get("vms", {})} == BASE.get("vms", {})
          and set(BASE.get("volumes", [])) <= set(volumes()), json.dumps(BASE.get("vms")))


def campaign(schedule_path):
    schedule = json.load(open(schedule_path))
    SCHEDULE.update(schedule)
    os.makedirs(os.path.join(OUT, "tmp"), exist_ok=True)
    digests = lean_digests()
    with open(os.path.join(OUT, "lean-digests.json"), "w") as handle:
        json.dump(digests, handle, indent=1)
    wakes = [] if os.environ.get("S04B_SKIP_SLEEP") == "1" else parse_wakes(os.environ.get("S04B_WAKES", ""))
    stage("setup")
    check("setup: the manager answers", manager_up())
    check("setup: a second lean bundle for update and rollback", bool(digests["alt"]), json.dumps(digests))
    try:
        density("lean", schedule["lean"]["count"], schedule["lean"]["minutes"])
        density("full", schedule["full"]["count"], schedule["full"]["minutes"])
        fleet = endurance(schedule, digests, wakes)
        reconcile(fleet)
    except LowDisk:
        stage("stopped-low-disk")
        sys.exit(3)
    stage("done")


# --- before the run ----------------------------------------------------------------

def preflight():
    """Refusals before anything changes, one line each."""
    refusals = []
    if lid() == "closed":
        refusals.append("the lid is closed (AppleClamshellState Yes); open it")
    if not on_ac():
        refusals.append("the Mac is on battery; connect power")
    free = free_bytes()
    if free < MIN_FREE_START:
        refusals.append(f"{free / 1e9:.0f} GB free, under 60 GB")
    if not answers():
        refusals.append("the manager doesn't answer; start it with `koala system start`")
    live = {v: s for v, s in states().items() if s not in ("Stopped", "Failed")}
    if live:
        refusals.append(f"VMs are live ({', '.join(live)}); the install would stop them")
    mine = [v for v in list(states()) + volumes() if v.startswith(PREFIX)]
    if mine:
        refusals.append(f"s04b- VMs or volumes exist from an earlier run: {', '.join(mine)}")
    busy = [PORT_BASE + i for i in range(SERVICES) if listening(PORT_BASE + i)]
    if busy:
        refusals.append(f"ports {busy} are in use (S04B_PORT_BASE)")
    if os.environ.get("S04B_SKIP_SLEEP") != "1" and os.environ.get("S04B_SCHEDULE"):
        schedule = json.load(open(os.environ["S04B_SCHEDULE"]))
        sleeps = [f for f in schedule["endurance"]["faults"] if f["kind"] == "sleep"]
        wakes = parse_wakes(os.environ.get("S04B_WAKES", ""))
        if len(wakes) != len(sleeps):
            refusals.append(f"the schedule has {len(sleeps)} sleeps and S04B_WAKES gives {len(wakes)} wakes "
                            "(see test-s04b.sh --plan)")
        scheduled = []
        for line in run("pmset", "-g", "sched").splitlines():
            found = re.search(r"wake(?:poweron)? at (\d\d/\d\d/\d{4} \d\d:\d\d:\d\d)", line)
            if found:
                scheduled.append(datetime.datetime.strptime(found.group(1), "%m/%d/%Y %H:%M:%S").timestamp())
        for wake in wakes:
            stamp = datetime.datetime.fromtimestamp(wake).isoformat(timespec="seconds")
            if wake < time.time() + 30 * 60:
                refusals.append(f"the wake at {stamp} is less than 30 minutes away")
            if not any(abs(s - wake) <= 1 for s in scheduled):
                refusals.append(f"no wake is scheduled at {stamp}; run the `sudo pmset schedule wake` line from --plan")
    for line in refusals:
        print(f"REFUSED {line}")
    with open(os.path.join(OUT, "preflight.json"), "w") as handle:
        json.dump({"refusals": refusals, "freeBytes": free, "lid": lid(), "ac": on_ac()}, handle, indent=1)
    sys.exit(2 if refusals else 0)


def take_baseline():
    every = processes()
    files = []
    for directory, _, names in os.walk(STORAGE):
        files += [os.path.relpath(os.path.join(directory, x), STORAGE) for x in names]
    allocated = sum(os.lstat(os.path.join(STORAGE, f)).st_blocks * 512 for f in files
                    if os.path.exists(os.path.join(STORAGE, f)))
    vz = [p for p in every if VZ in p["command"]]
    record = {
        "time": time.time(),
        "vms": states(),
        "volumes": volumes(),
        "vz": [identity(p) for p in vz],
        "vzHost": [f"{p['pid']} started {p['start']}" for p in vz],
        "zombies": [identity(p) for p in every if p["state"].startswith("Z")],
        "koala": [{"pid": p["pid"], "kind": koala_kind(p), "command": p["command"][-200:]} for p in every
                  if koala_kind(p) not in (None, "vz")],
        "runDirs": sorted(os.listdir(RUNTIME_ROOT)) if os.path.isdir(RUNTIME_ROOT) else [],
        "storageFiles": sorted(files),
        "storageAllocatedBytes": allocated,
        "cliTransfers": sorted(os.listdir(CLI_TRANSFERS)) if os.path.isdir(CLI_TRANSFERS) else [],
        "networkDiagnostics": len(os.listdir(os.path.join(CONFIG["stateRoot"], "network-diagnostics")))
        if os.path.isdir(os.path.join(CONFIG["stateRoot"], "network-diagnostics")) else 0,
        "managerLogBytes": log_size(),
        "freeBytes": free_bytes(),
        "storeOpen": {key: rows for key, rows in store().items() if key in OPEN_ROWS},
    }
    with open(os.path.join(OUT, "baseline.json"), "w") as handle:
        json.dump(record, handle, indent=1)
    print(json.dumps({k: (len(v) if isinstance(v, (list, dict)) else v) for k, v in record.items()}))


# --- the logout/login campaign --------------------------------------------------------

def logout_prepare():
    stage("logout-prepare")
    check("logout prepare: the manager answers", manager_up())
    for name in (n("lo0"), n("lo1")):
        timed("logout.create", name, "create", name, "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
              "--no-internet", "--wait", "--timeout", "180")
        timed("logout.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)
        ok, out, _ = timed("logout.write", name, "exec", name, "--", "/bin/sh", "-c",
                           "dd if=/dev/urandom of=/lo.bin bs=1M count=2 2>/dev/null && sync && sha256sum /lo.bin")
        append("fixtures.jsonl", {"name": name, "sha256": out.split()[0] if ok and out else ""})
    full = n("lofull")
    timed("logout.create", full, "create", full, "--catalog", "ubuntu-24.04", "--cpus", "2", "--memory", "1024",
          "--disk", "8192", "--no-internet", "--wait", "--timeout", "300")
    timed("logout.start", full, "start", full, "--wait", "--timeout", "900", timeout=960)
    environment_ready(full)
    # The long command, left running: its execution ID from exec's stderr.
    log = open(os.path.join(OUT, "logout-long.err"), "w")
    subprocess.Popen([K, "exec", n("lo0"), "--", "/bin/sleep", "600"], stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
    found = wait(lambda: re.search(r"execution ([0-9a-f-]{36})", open(log.name).read()), 60)
    check("logout prepare: the long command runs", bool(found), open(log.name).read()[-300:])
    running = [p for p in processes() if koala_kind(p) in ("manager", "worker", "net", "broker", "vz")]
    append("logout.jsonl", {"execution": found.group(1) if found else "", "time": time.time(),
                            "processes": [{"id": identity(p), "kind": koala_kind(p)} for p in running]})
    check("logout prepare: three VMs Running",
          all(states().get(v) == "Running" for v in (n("lo0"), n("lo1"), full)), json.dumps(states()))


def logout_check():
    stage("logout-check")
    record = [json.loads(line) for line in open(os.path.join(OUT, "logout.jsonl"))][-1]
    # Did the manager come back with the session (RunAtLoad), or does it need
    # `koala system start`? The installed LaunchAgent has RunAtLoad false.
    by_itself = bool(wait(answers, 30, 2.0))
    if not by_itself:
        timed("logout.system-start", "manager", "system", "start", "--timeout", "120", timeout=180)
    check("logout check: the manager answers after login", manager_up())
    live = {identity(p) for p in processes()}
    left = sorted(x["id"] for x in record["processes"] if x["id"] in live)
    vm_side = sorted(f"{x['kind']} {x['id']}" for x in record["processes"]
                     if x["id"] in live and x["kind"] not in ("manager", "broker"))
    append("logout-left.jsonl", {"managerByItself": by_itself, "before": len(record["processes"]), "left": left,
                                 "leftVMSide": vm_side})
    check("logout check: nothing of the session's VMs (worker, helper, Virtualization) outlived the logout",
          not vm_side, json.dumps(vm_side))
    names = (n("lo0"), n("lo1"), n("lofull"))
    after = states()
    check("logout check: no VM was started again by itself",
          all(after.get(v) in ("Stopped", "Failed") for v in names), json.dumps(after))
    code, out, err, _ = koala("--json", "execution", "inspect", record["execution"], timeout=60)
    try:
        execution = json.loads(out)
        execution = execution.get("execution", execution)
    except ValueError:
        execution = {}
    check("logout check: the long command ended (failed, lost or interrupted), never left running",
          execution.get("state") in ("failed", "lost", "interrupted") and (execution.get("reason") or execution.get("result")),
          json.dumps(execution)[:400])
    snapshot = store()
    check("logout check: no run is left with its termination unknown", not snapshot["liveRuns"],
          json.dumps(snapshot["liveRuns"]))
    expected = {r["name"]: r["sha256"] for r in map(json.loads, open(os.path.join(OUT, "fixtures.jsonl")))}
    for name in (n("lo0"), n("lo1")):
        timed("logout.restart", name, "start", name, "--wait", "--timeout", "300", timeout=360)
        code, out, _, _ = koala("exec", name, "--", "/bin/sh", "-c", "sha256sum /lo.bin", timeout=120)
        check(f"logout check: {name} starts again and its disk kept its bytes",
              code == 0 and expected.get(name) and out.split()[0] == expected[name], out[:120])
    timed("logout.restart", n("lofull"), "start", n("lofull"), "--wait", "--timeout", "900", timeout=960)
    check("logout check: lofull starts again with systemd and Docker", environment_ready(n("lofull")))
    for name in names:
        code, out, err, seconds = remove(name)
        op("logout.rm", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    inventory("logout", kept=[])


def main():
    global OUT, BASE
    phase = sys.argv[1]
    if phase == "plan":
        print_plan(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "")
        return
    OUT = sys.argv[-1]
    os.makedirs(OUT, exist_ok=True)
    load_config()
    try:
        BASE = json.load(open(os.path.join(OUT, "baseline.json")))
    except (OSError, ValueError):
        BASE = {}
    if phase == "preflight":
        preflight()
    elif phase == "baseline":
        take_baseline()
    elif phase == "campaign":
        campaign(sys.argv[2])
    elif phase == "logout-prepare":
        logout_prepare()
    elif phase == "logout-check":
        logout_check()
    else:
        sys.exit(f"unknown phase {phase}")


if __name__ == "__main__":
    main()
