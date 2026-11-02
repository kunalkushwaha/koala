#!/usr/bin/env python3
"""L16: S04B's endurance campaign on Linux, run as the user inside
test-l16.sh's container against the installed manager, with the real CLI.
See docs/tasks/L16.md. Phases (the first argument):

  campaign SCHEDULE OUT   the lean and full density stages, the endurance
                          stage with its faults, and the final
                          reconciliation;
  logout-prepare OUT      VMs running and a long command, before logout;
  logout-check OUT        after login: the VMs' states, the command's end,
                          the disks, and the inventory again.

Each phase appends to OUT: ops.jsonl (every workload operation: minute,
stage, kind, target, ok, seconds, detail), checks.jsonl (point checks:
stage, label, ok, detail), faults.jsonl (each fault: kind, minute, start,
end, target), and writes stage.json for the sampler. The validator
(validate_l16.py) decides PASS or FAIL; this driver only records.
"""
import glob
import hashlib
import io
import json
import os
import re
import signal
import socket
import sqlite3
import subprocess
import sys
import tarfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

HOME = os.path.expanduser("~")
K = f"{HOME}/payload/bin/koala"
REGISTRY = open(f"{HOME}/registry").read().strip()
IMAGE = REGISTRY + "/tools/busybox:v1"
SOCKET = os.environ["XDG_RUNTIME_DIR"] + "/koala/manager.sock"
CONFIG_PATH = sorted(glob.glob(f"{HOME}/.config/**/manager.json", recursive=True)
                     + glob.glob(f"{HOME}/.local/**/manager.json", recursive=True))[0]
CONFIG = json.load(open(CONFIG_PATH))
RUNTIME_ROOT = CONFIG["runtimeRoot"]
STATE_DB = os.path.join(CONFIG["stateRoot"], "state.sqlite3")
STORAGE = CONFIG["storageRoot"]
BUSYBOX = "/guest-tools/busybox"
SERVICES = 8
PORT_BASE = 18080
LOCK = threading.Lock()
OUT = None
STAGE = {"stage": "setup", "minute": 0}
SCHEDULE = {}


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
    """#279: what the host knows about a VM when an operation on it fails,
    while its run directory still exists (C18 removes it when the run
    ends). The first few failures per target, to failures/."""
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
        manager_log = glob.glob(f"{HOME}/.local/share/koala/logs/manager.log")
        if manager_log:
            with open(manager_log[0], "rb") as handle:
                handle.seek(max(0, os.path.getsize(manager_log[0]) - 20000))
                record["managerLog"] = handle.read().decode(errors="replace")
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
    return ok, out, err


def systemctl(*args):
    return subprocess.run(["systemctl", "--user", *args], capture_output=True, text=True)


def manager_pid():
    return int(systemctl("show", "-p", "MainPID", "--value", "koala-manager.service").stdout.strip() or 0)


def manager_up(seconds=180):
    systemctl("start", "koala-manager.service")
    deadline = time.time() + seconds
    while time.time() < deadline:
        if os.path.exists(SOCKET) and koala("list", timeout=20)[0] == 0:
            return True
        time.sleep(0.5)
    return False


def view(vm):
    code, out, _, _ = koala("inspect", vm, "--json", timeout=60)
    try:
        body = json.loads(out)
    except ValueError:
        return {}
    return body.get("vm", body) if isinstance(body, dict) else {}


def states():
    code, out, _, _ = koala("list", "--json", timeout=60)
    try:
        body = json.loads(out)
    except ValueError:
        return {}
    items = body.get("items", []) if isinstance(body, dict) else []
    return {v.get("name"): v.get("observedState") for v in items if isinstance(v, dict)}


def processes():
    found = []
    for name in os.listdir("/proc"):
        if not name.isdigit() or int(name) == os.getpid():
            continue
        try:
            raw = open(f"/proc/{name}/cmdline", "rb").read()
            line = raw.replace(b"\0", b" ").decode(errors="replace")
            fields = open(f"/proc/{name}/stat").read().rsplit(")", 1)[1].split()
        except OSError:
            continue
        try:
            exe = os.readlink(f"/proc/{name}/exe")
        except OSError:
            # A sandboxed helper isn't dumpable, so its exe can't be read
            # by its own user; its first argument names it.
            exe = raw.split(b"\0", 1)[0].decode(errors="replace")
        found.append({"pid": int(name), "exe": exe, "cmdline": line, "state": fields[0], "ppid": int(fields[1])})
    return found


def koala_processes():
    """Every VM-side process: workers, sandboxes, hypervisors, file servers, network helpers."""
    names = ("/koala-confine", "/cloud-hypervisor", "/virtiofsd", "/koala-net", "/koala-broker")
    return [p for p in processes() if p["exe"].endswith(names)
            or (p["exe"].endswith("/koala-manager") and "worker --run-dir" in p["cmdline"])]


def outer_supervisor(run_id):
    """The run's outer koala-confine: names the run, its parent isn't a koala-confine."""
    every = processes()
    confines = {p["pid"] for p in every if p["exe"].endswith("/koala-confine")}
    return [p for p in every if p["exe"].endswith("/koala-confine") and "--profile" in p["cmdline"]
            and run_id in p["cmdline"] and p["ppid"] not in confines]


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


# --- workloads ----------------------------------------------------------------

def job(kind, target):
    """One disposable job: page cache, logs, or the network."""
    commands = {
        "cache": "dd if=/dev/urandom of=/tmp/f bs=1M count=64 2>/dev/null && sha256sum /tmp/f && sync && echo cache-ok",
        "logs": "i=0; while [ $i -lt 2000 ]; do echo line-$i; i=$((i+1)); done; echo logs-ok",
        "net": "nslookup -timeout=2 -retry=1 example.com 192.168.127.1 2>&1 | head -6; echo net-ok",
    }
    expect = {
        "cache": lambda o: "cache-ok" in o,
        "logs": lambda o: o.count("\nline-") >= 1999 and "logs-ok" in o,
        "net": lambda o: "192.168.127.1" in o and "timed out" not in o and "net-ok" in o,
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
    ok, out, _ = timed("job.attach", tag, "attach", "--no-stdin", "--result-file", result, ids["executionId"],
                       timeout=240, expect=lambda o: f"attach-{tag}" in o)
    record = {"tag": tag, "time": time.time(), "minute": STAGE["minute"], **{k: ids.get(k) for k in ("vmId", "executionId", "runId")}}
    append("detached.jsonl", record)
    return record


def service_spec(i):
    return dict(name=f"svc{i}", volume=f"vol{i}", port=PORT_BASE + i)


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
    return f"svc{i}-" in token, token[-120:]


def probe_services(label_prefix="svc.http"):
    for i in range(SERVICES):
        started = time.time()
        ok, detail = serves(i)
        op(label_prefix, f"svc{i}", ok, time.time() - started, detail)


def service_round(i):
    """exec, cp in and back, logs: one service in turn."""
    name = f"svc{i}"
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
    name = f"svc{i}"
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
    """A busybox root for `docker import`, built here (no internet)."""
    path = os.path.join(OUT, "tmp", "rootfs.tar")
    if not os.path.exists(path):
        with tarfile.open(path, "w") as tar:
            info = tar.gettarinfo(BUSYBOX, arcname="bin/busybox")
            info.mode = 0o755
            with open(BUSYBOX, "rb") as handle:
                tar.addfile(info, handle)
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
    names = [f"d{kind[0]}{i}" for i in range(count)]
    control = "ctl"
    if kind == "lean":
        timed("ctl.create", control, "create", control, "--image", IMAGE, "--mode", "service", "--cpus", "1",
              "--memory", "256", "--disk", "1024", "--no-internet", "--wait", "--timeout", "180", "--",
              "/bin/sh", "-c", "mkdir -p /tmp/w && dd if=/dev/urandom of=/tmp/w/blob bs=1M count=2 2>/dev/null; "
              "exec /bin/busybox httpd -f -p 8080 -h /tmp/w")
        timed("ctl.start", control, "start", control, "--wait", "--timeout", "300", timeout=360)
    create = (lambda n: ["create", n, "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
                         "--no-internet", "--wait", "--timeout", "300"]) if kind == "lean" else \
             (lambda n: ["create", n, "--catalog", "ubuntu-24.04", "--cpus", "2", "--memory", "1024", "--disk", "8192",
                         "--no-internet", "--wait", "--timeout", "300"])
    for name in names:
        timed(f"density.{kind}.create", name, *create(name), timeout=360)
    started = time.time()
    with ThreadPoolExecutor(max_workers=count) as pool:
        results = list(pool.map(lambda n: (n, *koala("start", n, "--wait", "--timeout", "900", timeout=960)), names))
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
    check(f"density {kind}: VMs admitted and started", len(admitted) >= min(count, 16 if kind == "lean" else 4),
          json.dumps({"asked": count, "admitted": len(admitted), "groupSeconds": round(group, 1)}))
    append("density.jsonl", {"kind": kind, "asked": count, "admitted": len(admitted), "groupSeconds": round(group, 3)})
    begin = time.time()
    for minute in range(minutes):
        stage(f"density-{kind}", minute)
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
    append("density.jsonl", {"kind": kind, "teardownSeconds": round(teardown, 3)})
    check(f"density {kind}: every VM removed, nothing of theirs left",
          wait(lambda: not [n for n in states() if n in names], 120), json.dumps(states()))
    if kind == "full":
        code, out, err, seconds = remove(control)
        op("density.control-rm", control, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")


# --- faults ---------------------------------------------------------------------

def fault(kind, minute, target=""):
    record = {"kind": kind, "minute": minute, "start": time.time(), "target": target}
    stage("fault-" + kind, minute)
    return record


def fault_end(record, target=None):
    record["end"] = time.time()
    if target is not None:
        record["target"] = target
    append("faults.jsonl", record)
    stage("endurance", record["minute"])


def fleet_running(label, names):
    found = wait(lambda: (lambda s: all(s.get(n) == "Running" for n in names) and s)(states()), 120)
    check(label, bool(found), json.dumps(states()))


def no_duplicates(label, expected_running):
    """Exactly one hypervisor and one outer sandbox per running VM."""
    every = processes()
    hypervisors = [p for p in every if p["exe"].endswith("/cloud-hypervisor")]
    confines = {p["pid"] for p in every if p["exe"].endswith("/koala-confine")}
    outer = [p for p in every if p["exe"].endswith("/koala-confine") and "--profile" in p["cmdline"]
             and p["ppid"] not in confines]
    check(label, len(hypervisors) == expected_running and len(outer) == expected_running,
          json.dumps({"expected": expected_running, "hypervisors": len(hypervisors), "outer": len(outer)}))


def suspend_stand_in(minute, seconds, fleet):
    record = fault("suspend", minute, "manager+koala-net")
    systemctl("stop", "koala-manager.service")
    sessions = [p for p in processes() if p["exe"].endswith("/koala-net") and "--production" in p["cmdline"]]
    for p in sessions:
        try:
            os.kill(p["pid"], signal.SIGKILL)
        except OSError:
            pass
    record["sessionsKilled"] = len(sessions)
    time.sleep(seconds)
    check("suspend stand-in: the manager comes back", manager_up())
    fleet_running("suspend stand-in: every VM Running again (networks rebuilt)", fleet)
    for i in range(SERVICES):
        ok, took, detail = wait_serves(i, 90)
        check(f"suspend stand-in: svc{i} serves on its port again", ok, f"{took:.1f}s {detail}")
    no_duplicates("suspend stand-in: one hypervisor and one sandbox per running VM", len(fleet))
    fault_end(record)


def manager_kill(minute, fleet):
    record = fault("manager-kill", minute, "koala-manager")
    pid = manager_pid()
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError as error:
        check("manager kill: the manager was running", False, str(error))
    wait(lambda: manager_pid() != pid, 30, 0.2)
    alive = len([p for p in processes() if p["exe"].endswith("/cloud-hypervisor")])
    check("manager kill: the VMs keep running while it is down", alive == len(fleet), f"{alive} hypervisors")
    check("manager kill: the manager comes back", manager_up())
    fleet_running("manager kill: every VM Running", fleet)
    for i in range(SERVICES):
        ok, took, detail = wait_serves(i, 90)
        check(f"manager kill: svc{i} serves again", ok, f"{took:.1f}s {detail}")
    no_duplicates("manager kill: one hypervisor and one sandbox per running VM", len(fleet))
    fault_end(record)


def helper_loss(minute, fleet):
    record = fault("helper-loss", minute)
    before = states()
    sessions = sorted((p for p in processes() if p["exe"].endswith("/koala-net") and "--production" in p["cmdline"]),
                      key=lambda p: p["pid"])
    check("helper loss: one network session per running VM", len(sessions) == len(fleet),
          f"{len(sessions)} sessions, {len(fleet)} VMs")
    victim = sessions[len(sessions) // 2] if sessions else None
    if victim:
        os.kill(victim["pid"], signal.SIGKILL)
    degraded = wait(lambda: [n for n, s in states().items() if s == "Degraded"], 60)
    check("helper loss: exactly one VM shows Degraded", isinstance(degraded, list) and len(degraded) == 1,
          json.dumps({"before": before, "after": states()}))
    target = degraded[0] if degraded else ""
    others = [n for n in fleet if n != target]
    check("helper loss: every other VM stays Running", all(states().get(n) == "Running" for n in others),
          json.dumps(states()))
    if target:
        ok = timed("fault.stop", target, "stop", target, "--wait", "--timeout", "180", timeout=240)[0]
        ok = ok and timed("fault.start", target, "start", target, "--wait", "--timeout", "900", timeout=960)[0]
        check(f"helper loss: {target} stopped and started is Running", ok and states().get(target) == "Running",
              json.dumps(states()))
        if target.startswith("svc"):
            ok, took, detail = wait_serves(int(target[3:]), 90)
            check(f"helper loss: {target} serves again", ok, detail)
        else:
            check(f"helper loss: {target} is ready again", environment_ready(target))
    no_duplicates("helper loss: one hypervisor and one sandbox per running VM", len(fleet))
    fault_end(record, target)


def worker_loss(minute, fleet, i):
    name = f"svc{i}"
    record = fault("worker-loss", minute, name)
    run_id = view(name).get("currentRunId", "")
    outer = outer_supervisor(run_id) if run_id else []
    check("worker loss: the service's sandbox is found", len(outer) == 1, json.dumps(outer)[:300])
    for p in outer:
        os.kill(p["pid"], signal.SIGKILL)
    ended = wait(lambda: states().get(name) in ("Failed", "Stopped"), 120)
    v = view(name)
    check(f"worker loss: {name} ends Failed with a reason", ended and v.get("observedState") == "Failed"
          and (v.get("lastFailure") or {}).get("code"), json.dumps({k: v.get(k) for k in ("observedState", "lastFailure")}))
    check("worker loss: nothing of its run is left", wait(lambda: not [p for p in processes() if run_id in p["cmdline"]], 60),
          json.dumps([p["cmdline"][:160] for p in processes() if run_id and run_id in p["cmdline"]]))
    others = [n for n in fleet if n != name]
    check("worker loss: every other VM stays Running", all(states().get(n) == "Running" for n in others),
          json.dumps(states()))
    ok = timed("fault.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)[0]
    ok, took, detail = wait_serves(i, 90)
    check(f"worker loss: {name} started again serves, its volume intact", ok and volume_hash(name)[0], detail)
    no_duplicates("worker loss: one hypervisor and one sandbox per running VM", len(fleet))
    fault_end(record)


def runtime_switch(minute, i, digest, rollback):
    name = f"svc{i}"
    kind = "rollback" if rollback else "update"
    record = fault(kind, minute, name)
    ok = timed("fault.stop", name, "stop", name, "--wait", "--timeout", "180", timeout=240)[0]
    args = ["runtime", "update", name, "--bundle", digest] + (["--rollback"] if rollback else []) + ["--wait"]
    ok = ok and timed(f"runtime.{kind}", name, *args, timeout=600)[0]
    ok = ok and timed("fault.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)[0]
    v = view(name)
    check(f"runtime {kind}: {name} runs on the selected bundle", ok and digest in json.dumps(v),
          json.dumps(v.get("runtime"))[:300])
    served, took, detail = wait_serves(i, 90)
    check(f"runtime {kind}: {name} serves, its volume intact", served and volume_hash(name)[0], detail)
    fault_end(record)


# --- the campaign ------------------------------------------------------------------

def endurance(schedule, digests):
    plan = schedule["endurance"]
    minutes = plan["minutes"]
    stage("endurance-setup")
    # keep: a stopped lean VM whose disk must keep its bytes to the end.
    timed("keep.create", "keep", "create", "keep", "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
          "--no-internet", "--wait", "--timeout", "180")
    timed("keep.start", "keep", "start", "keep", "--wait", "--timeout", "300", timeout=360)
    ok, out, _ = timed("keep.write", "keep", "exec", "keep", "--", "/bin/sh", "-c",
                       "dd if=/dev/urandom of=/keep.bin bs=1M count=4 2>/dev/null && sync && sha256sum /keep.bin")
    append("fixtures.jsonl", {"name": "keep", "sha256": out.split()[0] if ok and out else ""})
    timed("keep.stop", "keep", "stop", "keep", "--wait", "--timeout", "180", timeout=240)
    for i in range(SERVICES):
        timed("volume.create", f"vol{i}", "volume", "create", f"vol{i}", "--size", "256MiB", "--wait", "--timeout", "120")
        create_service(i, seed=True)
    for name in ("env0", "env1"):
        create_environment(name)
    fleet = [f"svc{i}" for i in range(SERVICES)] + ["env0", "env1"]
    check("endurance: the fleet is Running", all(states().get(n) == "Running" for n in fleet), json.dumps(states()))
    faults = {f["at"]: f for f in plan["faults"]}
    pinned = {}
    jobs = ("cache", "logs", "net")
    begin = time.time()
    append("schedule.jsonl", {"stage": "endurance", "begin": begin, "minutes": minutes})
    for minute in range(minutes):
        stage("endurance", minute)
        at = begin + 60 * minute
        late = time.time() - at
        if late < 0:
            time.sleep(-late)
        append("ticks.jsonl", {"minute": minute, "time": time.time(), "late": round(max(late, 0), 1)})
        f = faults.get(minute)
        if f:
            if f["kind"] == "suspend":
                suspend_stand_in(minute, plan["suspendSeconds"], fleet)
            elif f["kind"] == "manager-kill":
                manager_kill(minute, fleet)
            elif f["kind"] == "helper-loss":
                helper_loss(minute, fleet)
            elif f["kind"] == "worker-loss":
                worker_loss(minute, fleet, f["service"])
            elif f["kind"] == "update":
                runtime_switch(minute, f["service"], digests["lean1"], rollback=False)
                pinned[f["service"]] = True
            elif f["kind"] == "rollback":
                runtime_switch(minute, f["service"], digests["lean2"], rollback=True)
                pinned.pop(f["service"], None)
        job(jobs[minute % len(jobs)], f"m{minute}")
        probe_services()
        service_round(minute % SERVICES)
        if minute % plan["statsEvery"] == 0:
            timed("stats", "all", "stats", "--json", timeout=120)
            for name in ("env0", "env1"):
                docker_echo(name)
        if minute % plan["attachEvery"] == 0 or minute == minutes - 1:
            detached_job(f"m{minute}")
        if minute % plan["replaceEvery"] == plan["replaceEvery"] // 2:
            i = (minute // plan["replaceEvery"]) % SERVICES
            if i in pinned:
                i = (i + 1) % SERVICES
            replace_service(i)
        if minute % plan["fullRestartEvery"] == plan["fullRestartEvery"] // 2:
            restart_environment(f"env{(minute // plan['fullRestartEvery']) % 2}")
    append("schedule.jsonl", {"stage": "endurance", "end": time.time()})
    return fleet


def reconcile(fleet):
    stage("final")
    for name in fleet:
        timed("final.stop", name, "stop", name, "--wait", "--timeout", "300", timeout=360)
        timed("final.rm", name, "rm", name, "--wait", "--timeout", "300", timeout=360)
    expected = {r["name"]: r["sha256"] for r in map(json.loads, open(os.path.join(OUT, "fixtures.jsonl")))}
    timed("final.keep-start", "keep", "start", "keep", "--wait", "--timeout", "300", timeout=360)
    code, out, _, _ = koala("exec", "keep", "--", "/bin/sh", "-c", "sha256sum /keep.bin", timeout=120)
    check("final: keep's disk kept its bytes", code == 0 and expected.get("keep") and out.split()[0] == expected["keep"],
          f"{out[:100]} expected {expected.get('keep')}")
    timed("final.keep-stop", "keep", "stop", "keep", "--wait", "--timeout", "180", timeout=240)
    for i in range(SERVICES):
        name = f"vchk{i}"
        timed("final.vchk-create", name, "create", name, "--image", IMAGE, "--cpus", "1", "--memory", "256",
              "--disk", "1024", "--no-internet", "--volume", f"vol{i}:/data", "--wait", "--timeout", "180")
        timed("final.vchk-start", name, "start", name, "--wait", "--timeout", "300", timeout=360)
        same, detail = volume_hash(name)
        check(f"final: vol{i} kept its bytes", same, detail)
        code, out, err, seconds = remove(name)
        op("final.vchk-rm", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    # Retention: the first detached job's logs are past completedRetentionHours
    # (1 h); the manager prunes about once a minute. A short run waits for it.
    records = [json.loads(l) for l in open(os.path.join(OUT, "detached.jsonl"))]
    first, last = records[0], records[-1]
    due = first["time"] + 3600 + 150
    if not SCHEDULE.get("retention", True):
        check("final: retention not checked (this schedule skips it)", False)
        records = []
    elif time.time() < due:
        stage("final-retention-wait")
        time.sleep(due - time.time())
        stage("final")
    for label, record, gone in ((("the first hour's job", first, True), ("the last job", last, False)) if records else ()):
        code, out, err, _ = koala("logs", record["vmId"], "--execution", record["executionId"], "--run", record["runId"],
                                  timeout=120)
        text = out + err
        if gone:
            check(f"final: {label}'s logs expired through retention", code != 0 and
                  re.search(r"RETENTION_EXPIRED|410|expired", text, re.I), f"exit {code}: {text[-300:]}")
        else:
            check(f"final: {label}'s logs are still there", code == 0 and f"attach-{record['tag']}" in text,
                  f"exit {code}: {text[-300:]}")
    inventory("final")


def inventory(label):
    left = wait(lambda: not koala_processes(), 60) or koala_processes()
    check(f"{label}: no worker, sandbox, hypervisor, file server or network helper left", left is True,
          json.dumps([p["cmdline"][:160] for p in koala_processes()]))
    zombies = [p for p in processes() if p["state"] == "Z"]
    check(f"{label}: no zombie", not zombies, json.dumps(zombies)[:300])
    run_root = os.path.join(os.environ["XDG_RUNTIME_DIR"], "koala")
    for what, pattern in (("run directory", os.path.join(RUNTIME_ROOT, "*")), ("hypervisor directory", os.path.join(run_root, "c", "*"))):
        leftovers = glob.glob(pattern)
        contents = {d: sorted(os.listdir(d))[:8] for d in leftovers[:5] if os.path.isdir(d)}
        append("final.jsonl", {"label": label, "leftover": what, "count": len(leftovers), "sample": contents})
        check(f"{label}: no {what} left", not leftovers, f"{len(leftovers)} left, e.g. {json.dumps(contents)[:400]}")
    snapshot = store()
    check(f"{label}: the database is sound", snapshot["integrity"] == ["ok"] and not snapshot["foreignKeys"],
          json.dumps(snapshot["integrity"] + snapshot["foreignKeys"]))
    for key in ("liveRuns", "liveLeases", "liveReservations", "openCleanup", "openOperations"):
        check(f"{label}: no {key}", not snapshot[key], json.dumps(snapshot[key])[:300])
    listeners = subprocess.run(["ss", "-Hltnup"], capture_output=True, text=True).stdout
    mine = [l for l in listeners.splitlines() if re.search(r'"(koala[^"]*|cloud-hypervisor|virtiofsd)"', l)]
    check(f"{label}: no TCP or UDP listener of Koala's", not mine, "\n".join(mine))
    disks = [d[3] for d in snapshot["disks"]]
    files = []
    for directory, _, names in os.walk(STORAGE):
        files += [os.path.relpath(os.path.join(directory, n), STORAGE) for n in names]
    orphans = [f for f in files if not any(f == d or f.startswith(d.rstrip("/") + "/") for d in disks)
               and not f.endswith((".lock", ".json")) and "template" not in f]
    append("final.jsonl", {"label": label, "disks": snapshot["disks"], "files": files, "orphans": orphans})
    check(f"{label}: no storage file without its disk", not orphans, json.dumps(orphans)[:400])


def campaign(schedule_path):
    schedule = json.load(open(schedule_path))
    SCHEDULE.update(schedule)
    os.makedirs(os.path.join(OUT, "tmp"), exist_ok=True)
    digests = json.load(open(os.path.join(HOME, "lean-digests.json")))
    stage("setup")
    check("setup: the manager answers", manager_up())
    density("lean", schedule["lean"]["count"], schedule["lean"]["minutes"])
    density("full", schedule["full"]["count"], schedule["full"]["minutes"])
    fleet = endurance(schedule, digests)
    reconcile(fleet)
    stage("done")


def logout_prepare():
    stage("logout-prepare")
    for name in ("lo0", "lo1"):
        timed("logout.create", name, "create", name, "--image", IMAGE, "--cpus", "1", "--memory", "256", "--disk", "1024",
              "--no-internet", "--wait", "--timeout", "180")
        timed("logout.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)
        ok, out, _ = timed("logout.write", name, "exec", name, "--", "/bin/sh", "-c",
                           "dd if=/dev/urandom of=/lo.bin bs=1M count=2 2>/dev/null && sync && sha256sum /lo.bin")
        append("fixtures.jsonl", {"name": name, "sha256": out.split()[0] if ok and out else ""})
    timed("logout.create", "lofull", "create", "lofull", "--catalog", "ubuntu-24.04", "--cpus", "2", "--memory", "1024",
          "--disk", "8192", "--no-internet", "--wait", "--timeout", "300")
    timed("logout.start", "lofull", "start", "lofull", "--wait", "--timeout", "900", timeout=960)
    environment_ready("lofull")
    # The long command, left running: its execution ID from exec's stderr.
    log = open(os.path.join(OUT, "logout-long.err"), "w")
    subprocess.Popen([K, "exec", "lo0", "--", "/bin/sleep", "600"], stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
    found = wait(lambda: re.search(r"execution ([0-9a-f-]{36})", open(log.name).read()), 60)
    check("logout prepare: the long command runs", bool(found), open(log.name).read()[-300:])
    append("logout.jsonl", {"execution": found.group(1) if found else "", "time": time.time()})
    check("logout prepare: three VMs Running",
          all(states().get(n) == "Running" for n in ("lo0", "lo1", "lofull")), json.dumps(states()))


def logout_check():
    stage("logout-check")
    timed("logout.system-start", "manager", "system", "start", "--timeout", "120", timeout=180)
    check("logout check: the manager answers after login", manager_up())
    after = states()
    check("logout check: no VM was started again by itself",
          all(after.get(n) in ("Stopped", "Failed") for n in ("lo0", "lo1", "lofull")), json.dumps(after))
    record = [json.loads(l) for l in open(os.path.join(OUT, "logout.jsonl"))][-1]
    code, out, err, _ = koala("--json", "execution", "inspect", record["execution"], timeout=60)
    try:
        execution = json.loads(out)
        execution = execution.get("execution", execution)
    except ValueError:
        execution = {}
    check("logout check: the long command ended failed, with its reason, never left running",
          execution.get("state") == "failed" and execution.get("reason"), json.dumps(execution)[:400])
    snapshot = store()
    check("logout check: no run is left with its termination unknown", not snapshot["liveRuns"],
          json.dumps(snapshot["liveRuns"]))
    expected = {r["name"]: r["sha256"] for r in map(json.loads, open(os.path.join(OUT, "fixtures.jsonl")))}
    for name in ("lo0", "lo1"):
        timed("logout.restart", name, "start", name, "--wait", "--timeout", "300", timeout=360)
        code, out, _, _ = koala("exec", name, "--", "/bin/sh", "-c", "sha256sum /lo.bin", timeout=120)
        check(f"logout check: {name} starts again and its disk kept its bytes",
              code == 0 and expected.get(name) and out.split()[0] == expected[name], out[:120])
    timed("logout.restart", "lofull", "start", "lofull", "--wait", "--timeout", "900", timeout=960)
    check("logout check: lofull starts again with systemd and Docker", environment_ready("lofull"))
    for name in ("lo0", "lo1", "lofull"):
        code, out, err, seconds = remove(name)
        op("logout.rm", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    inventory("logout")


def restarts(cycles):
    """#279: the 8-hour run's failure, targeted. Two full VMs restarted in
    turn, each restart followed by readiness, the image check, the ticker
    and a `docker run`, while a lean VM takes commands and short jobs run
    beside them (the 8-hour run's load around the failed restart)."""
    os.makedirs(os.path.join(OUT, "tmp"), exist_ok=True)
    stage("setup")
    check("setup: the manager answers", manager_up())
    for name in ("env0", "env1"):
        check(f"setup: {name} created and ready", create_environment(name))
    timed("svc.create", "lean0", "create", "lean0", "--image", IMAGE, "--cpus", "1", "--memory", "256",
          "--disk", "1024", "--no-internet", "--wait", "--timeout", "180")
    timed("svc.start", "lean0", "start", "lean0", "--wait", "--timeout", "300", timeout=360)
    done = threading.Event()

    def load():
        while not done.is_set():
            try:
                job("logs", "load")
                timed("lean.exec", "lean0", "exec", "lean0", "--", "/bin/sh", "-c", "echo lean-ok",
                      expect=lambda o: "lean-ok" in o)
            except Exception as error:  # recorded, and the load goes on
                op("load.error", "load", False, 0, repr(error))
            done.wait(2)

    loader = threading.Thread(target=load, daemon=True)
    loader.start()
    for cycle in range(cycles):
        stage("restarts", cycle)
        name, other = ("env0", "env1") if cycle % 2 == 0 else ("env1", "env0")
        restart_environment(name)
        docker_echo(name)
        docker_echo(other)
    done.set()
    loader.join(timeout=600)
    stage("cleanup")
    for name in ("env0", "env1", "lean0"):
        code, out, err, seconds = remove(name)
        op("restarts.rm", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    inventory("restarts")
    stage("done")


def scenarios(cycles):
    """#279, the 8-hour run's faults around its failure, without the rest
    of the campaign: two full VMs and two lean VMs; each cycle restarts a
    full VM in turn and then injects one fault, rotating through worker
    loss, manager kill, suspend stand-in, network helper loss and a
    runtime update or rollback. After each step every VM takes a command
    (`docker run` in the full ones). Short, detached and attached jobs run
    beside them."""
    os.makedirs(os.path.join(OUT, "tmp"), exist_ok=True)
    digests = json.load(open(os.path.join(HOME, "lean-digests.json")))
    stage("setup")
    check("setup: the manager answers", manager_up())
    fleet = ["env0", "env1", "lean0", "lean1"]
    for name in ("env0", "env1"):
        check(f"setup: {name} created and ready", create_environment(name))
    for name in ("lean0", "lean1"):
        timed("lean.create", name, "create", name, "--image", IMAGE, "--cpus", "1", "--memory", "256",
              "--disk", "1024", "--no-internet", "--wait", "--timeout", "180")
        timed("lean.start", name, "start", name, "--wait", "--timeout", "300", timeout=360)
    done = threading.Event()
    # The load stops while a fault is injected, as in the campaign, where
    # no work is sent while the manager is deliberately down.
    quiet = threading.Lock()

    def load():
        n = 0
        while not done.is_set():
            with quiet:
                try:
                    job("logs", "load")
                    if n % 3 == 0:
                        detached_job(f"c{STAGE['minute']}-{n}")
                except Exception as error:  # recorded, and the load goes on
                    op("load.error", "load", False, 0, repr(error))
            n += 1
            done.wait(2)

    def one_each(label):
        """Exactly one hypervisor and one outer sandbox for each fleet VM
        (the load's job VMs come and go beside them)."""
        every = processes()
        parent = {p["pid"]: p["ppid"] for p in every}

        def under(pid, root):
            while pid and pid != root:
                pid = parent.get(pid, 0)
            return pid == root

        counts = {}
        for name in fleet:
            run_id = view(name).get("currentRunId") or ""
            outer = outer_supervisor(run_id) if run_id else []
            hypervisors = [p for p in every if p["exe"].endswith("/cloud-hypervisor")
                           and any(under(p["pid"], o["pid"]) for o in outer)]
            counts[name] = (len(hypervisors), len(outer))
        check(label, all(c == (1, 1) for c in counts.values()), json.dumps(counts))

    def probe(label):
        for name in ("env0", "env1"):
            docker_echo(name)
        for name in ("lean0", "lean1"):
            timed("lean.exec", name, "exec", name, "--", "/bin/sh", "-c", "echo lean-ok",
                  expect=lambda o: "lean-ok" in o)
        found = wait(lambda: (lambda st: all(st.get(n) == "Running" for n in fleet) and st)(states()), 120)
        check(f"{label}: every VM Running", bool(found), json.dumps(states()))

    def sessions():
        return sorted((p for p in processes() if p["exe"].endswith("/koala-net") and "--production" in p["cmdline"]),
                      key=lambda p: p["pid"])

    def restart(name):
        ok = timed("fault.stop", name, "stop", name, "--wait", "--timeout", "300", timeout=360)[0]
        ok = ok and timed("fault.start", name, "start", name, "--wait", "--timeout", "900", timeout=960)[0]
        return ok and (environment_ready(name) if name.startswith("env") else True)

    loader = threading.Thread(target=load, daemon=True)
    loader.start()
    for cycle in range(cycles):
        stage("scenarios", cycle)
        name = "env0" if cycle % 2 == 0 else "env1"
        restart_environment(name)
        probe(f"cycle {cycle} restart {name}")
        kind = ("worker-loss", "manager-kill", "suspend", "helper-loss", "runtime")[cycle % 5]
        quiet.acquire()
        record = fault(kind, cycle, "")
        stage("scenarios", cycle)
        if kind == "worker-loss":
            run_id = view("lean1").get("currentRunId", "")
            for p in (outer_supervisor(run_id) if run_id else []):
                os.kill(p["pid"], signal.SIGKILL)
            check(f"cycle {cycle} worker loss: lean1 ends Failed",
                  wait(lambda: states().get("lean1") in ("Failed", "Stopped"), 120), json.dumps(states()))
            timed("fault.start", "lean1", "start", "lean1", "--wait", "--timeout", "300", timeout=360)
        elif kind == "manager-kill":
            pid = manager_pid()
            os.kill(pid, signal.SIGKILL)
            wait(lambda: manager_pid() != pid, 30, 0.2)
            check(f"cycle {cycle} manager kill: the manager comes back", manager_up())
        elif kind == "suspend":
            systemctl("stop", "koala-manager.service")
            for p in sessions():
                try:
                    os.kill(p["pid"], signal.SIGKILL)
                except OSError:
                    pass
            time.sleep(30)
            check(f"cycle {cycle} suspend stand-in: the manager comes back", manager_up())
        elif kind == "helper-loss":
            live = sessions()
            if live:
                os.kill(live[cycle % len(live)]["pid"], signal.SIGKILL)
            degraded = wait(lambda: [n for n, st in states().items() if st == "Degraded"], 60)
            check(f"cycle {cycle} helper loss: one VM Degraded", isinstance(degraded, list) and len(degraded) == 1,
                  json.dumps(states()))
            for target in (degraded or []):
                record["target"] = target
                check(f"cycle {cycle} helper loss: {target} restarts", restart(target))
        else:
            rollback = (cycle // 5) % 2 == 1
            ok = timed("fault.stop", "lean1", "stop", "lean1", "--wait", "--timeout", "180", timeout=240)[0]
            args = ["runtime", "update", "lean1", "--bundle", digests["lean2" if rollback else "lean1"]]
            ok = ok and timed("runtime." + ("rollback" if rollback else "update"), "lean1",
                              *(args + (["--rollback"] if rollback else []) + ["--wait"]), timeout=600)[0]
            ok and timed("fault.start", "lean1", "start", "lean1", "--wait", "--timeout", "300", timeout=360)
        if kind in ("manager-kill", "suspend"):
            # The restarted manager rebuilds each VM's network, holding the
            # VM meanwhile (another operation gets 409): wait until every VM
            # takes a command, as the campaign waits for its services,
            # within limits.md's "about 10 s" with margin.
            began = time.time()
            rebuilt = wait(lambda: all(view(n).get("observedState") == "Running"
                                       and koala("exec", n, "--", "/bin/sh", "-c", "true", timeout=60)[0] == 0
                                       for n in fleet), 90)
            check(f"cycle {cycle} {kind}: every VM Running and taking commands again",
                  bool(rebuilt), f"{time.time() - began:.1f}s {json.dumps(states())}")
            record["rebuiltSeconds"] = round(time.time() - began, 1)
        fault_end(record)
        stage("scenarios", cycle)
        probe(f"cycle {cycle} after {kind}")
        quiet.release()
        one_each(f"cycle {cycle}: one hypervisor and one sandbox per VM")
    done.set()
    loader.join(timeout=600)
    stage("cleanup")
    for name in fleet:
        code, out, err, seconds = remove(name)
        op("scenarios.rm", name, code == 0, seconds, f"exit {code}: {out[-200:]} {err[-200:]}")
    inventory("scenarios")
    stage("done")


def main():
    global OUT
    phase = sys.argv[1]
    OUT = sys.argv[-1]
    os.makedirs(OUT, exist_ok=True)
    if phase == "campaign":
        campaign(sys.argv[2])
    elif phase == "logout-prepare":
        logout_prepare()
    elif phase == "logout-check":
        logout_check()
    elif phase == "restarts":
        restarts(int(sys.argv[2]))
    elif phase == "scenarios":
        scenarios(int(sys.argv[2]))
    else:
        sys.exit(f"unknown phase {phase}")


if __name__ == "__main__":
    main()
