#!/usr/bin/env python3
"""S04A1: the crash cases, on a real koala-manager under its own launchd job
(see test-s04a1.sh). One case per manifest point:

  1. its VM, made with fault points off;
  2. the fault file armed, and the scenario's request sent with a fresh key;
  3. the marker written and the manager gone (an injected crash only);
  4. fault points off, the manager relaunched, the same request sent with the
     same key;
  5. settled, then a snapshot (API, store, processes, the control VM), then
     the case's VMs removed.

S04A2A adds, from its manifest's `profile`, `expect` and point names:
  - a `worker.` point is armed in the worker's run directory (or, during a
    start, handed over by the manager), and its marker is written there;
    the manager stays up;
  - `idle-kill`: the worker of an idle VM is killed, only if its PID's start
    identity is the one the store holds; `manager-restart`: the manager is
    restarted under the VM;
  - full VMs (`catalog:fixture-full`);
  - Virtualization processes, with the VMs whose disks they hold;
  - after the snapshot, the VM is started again and runs a command.

S04A2B1 adds, with KOALA_S04A_REGISTRY (an offline registry; its
`tools/busybox` is every VM's image) and KOALA_S04A_EXTRACTOR:
  - `pull`: an image pull with a key, of `unique/N` (a new image each case,
    so the extractor runs); an `extractor.` point is handed by the manager to
    its extractor, which crashes while the manager stays up; a `create` with
    an `extractor.` point does the same through a VM create;
  - the image store's staging, trash and blobs with no row, at the crash and
    after recovery, and the extractor processes;
  - after the snapshot, the image pulls again and a VM made from it starts
    and reads its unique file;
  - `extractor-orphan`: the real extractor, blocked reading its plan, outlives
    its parent by at most 3 s;
  - `cli-pull` (KOALA_S04A_CLI): the real `koala image pull --wait`, as a
    person runs it, through the crash; what it prints is kept.

S04A2B2 adds `koala cp` cases (KOALA_S04A_TRANSFER_HELPER, a fault build of
koala-transfer): the real CLI, with the run's own HOME, copies into (`cp-push`)
or out of (`cp-pull`) a busybox VM while KOALA_TRANSFER_FAULT kills its helper
at a point, or the CLI itself is killed after its first progress line
(`cp-kill-push`, `cp-kill-pull`). Recorded: what the CLI printed and how long
it took, the server's record, the destination and any staging on both sides,
the CLI's records, and helper processes.

S04A2B3a adds `net` cases: a VM publishing 127.0.0.1:P to busybox httpd on
8080 (and, in such a manifest, the control VM too). A `net.` point is handed
by the manager to that VM's koala-net, at start or (`trigger: connect`) when
a host connection reaches P. Recorded: the start's outcome, the VM's state
and events, the helper's own diagnostics line, whether P still listens,
whether the VM still runs a command, recovery (a stop and start, or a
manager restart: `then: restart-manager`), zombie or stray helpers, and
whether the control VM still serves its port.

S04A2B3b adds `broker` cases (the manifest's control VM and case VMs are
granted the policy `s04a-none`, auth scheme none, upstream B01A1's echo): a
`broker.` point is delivered by the supervisor to the running broker, then
triggered by a granted VM's start, a guest call (and, `call-then-credential`,
a credential check at once, which restarts the broker first), or its stop. Recorded: the broker's own line, whether
guest calls work again and how soon (the case VM's and the control VM's),
zombie and stray brokers.

  s04a1_driver.py CONFIG LABEL EVIDENCE IDENTITY_TOOL MANIFEST [POINT...]

Each case is written to EVIDENCE/cases/NN-POINT.json."""
import base64
import glob
import hashlib
import http.client
import json
import os
import pwd
import socket
import sqlite3
import subprocess
import sys
import time
import signal
import threading
import uuid
from pathlib import Path

CONFIG, LABEL, EVIDENCE, IDENTITY, MANIFEST = sys.argv[1:6]
ONLY = set(sys.argv[6:])
config = json.load(open(CONFIG))
SOCKET = config["socket"]
STATE_DB = os.path.join(config["stateRoot"], "state.sqlite3")
STORAGE = config["storageRoot"]
RUNTIME_ROOT = config["runtimeRoot"]
RUN = str(Path(CONFIG).parent)
FAULT_FILE = os.path.join(RUN, "fault.json")
MARKERS = os.path.join(RUN, "markers")
SERVICE = f"gui/{os.getuid()}/{LABEL}"
IMAGE = {"kind": "oci", "reference": "docker.io/library/alpine:3", "platform": "linux/arm64"}
REGISTRY = os.environ.get("KOALA_S04A_REGISTRY")
EXTRACTOR = os.environ.get("KOALA_S04A_EXTRACTOR")
CLI = os.environ.get("KOALA_S04A_CLI")
TRANSFER_HELPER = os.environ.get("KOALA_S04A_TRANSFER_HELPER")
CLI_HOME = os.path.join(RUN, "cli-home")
CLI_RECORDS = os.path.join(CLI_HOME, "Library/Application Support/Koala/cli-transfers")
# The user's own records, which a run must never touch. Foundation finds the
# home directory from the account, not $HOME (CFFIXED_USER_HOME overrides it).
USER_RECORDS = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, "Library/Application Support/Koala/cli-transfers")
BUSYBOX = "/bin/busybox"
ARTIFACTS = config["artifactRoot"]
if REGISTRY:  # S04A2B1: offline; busybox has no /bin/true
    IMAGE = {"kind": "oci", "reference": f"{REGISTRY}/tools/busybox:v1", "platform": "linux/arm64"}
TRUE = ["/bin/sh", "-c", "true"] if REGISTRY else ["/bin/true"]
RESOURCES = {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024}
FULL_IMAGE = {"kind": "catalog", "reference": "fixture-full", "platform": "linux/arm64"}
os.makedirs(MARKERS, exist_ok=True)
os.makedirs(os.path.join(EVIDENCE, "cases"), exist_ok=True)


class UnixConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("koala", timeout=timeout)
        self.unix = path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self.unix)
        self.sock = sock


def api(method, path, body=None, key=None, timeout=60):
    """One request; never raises. A lost connection is an `error`."""
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Idempotency-Key"] = key
    try:
        connection = UnixConnection(SOCKET, timeout)
        connection.request(method, path, body=None if body is None else json.dumps(body, sort_keys=True),
                           headers=headers)
        response = connection.getresponse()
        raw = response.read()
        connection.close()
        try:
            parsed = json.loads(raw) if raw else None
        except ValueError:
            parsed = raw.decode(errors="replace")[:500]
        return {"status": response.status, "body": parsed}
    except Exception as error:  # the manager crashed mid-request, or isn't up
        return {"status": None, "error": f"{type(error).__name__}: {error}"}


def manager_pid():
    out = subprocess.run(["launchctl", "print", SERVICE], capture_output=True, text=True).stdout
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("pid = "):
            return int(line.split("=", 1)[1])
    return None


def wait(predicate, timeout, step=0.5):
    deadline = time.time() + timeout
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return None


def wait_api(timeout=120):
    return wait(lambda: api("GET", "/v1/system", timeout=5).get("status") == 200, timeout)


def relaunch():
    subprocess.run(["launchctl", "kickstart", SERVICE], capture_output=True)
    return wait_api()


def set_fault(point, marker):
    temporary = FAULT_FILE + ".tmp"
    with open(temporary, "w") as handle:
        json.dump({"point": point, "marker": marker} if point else {}, handle)
    os.replace(temporary, FAULT_FILE)


def operation(op_id, timeout=300):
    """The operation once terminal (or the last view)."""
    last = {}

    def done():
        nonlocal last
        last = api("GET", f"/v1/operations/{op_id}")
        return (last.get("body") or {}).get("state") in ("succeeded", "failed", "cancelled")
    wait(done, timeout)
    return last.get("body")


def vm_view(vm_id):
    return api("GET", f"/v1/vms/{vm_id}")


def vm_state(vm_id):
    reply = vm_view(vm_id)
    body = reply.get("body") or {}
    return reply.get("status"), (body.get("vm") or body).get("observedState") if isinstance(body, dict) else None


def wait_state(vm_id, states, timeout=300):
    return wait(lambda: vm_state(vm_id)[1] in states, timeout)


def find_vm(name):
    listing = api("GET", "/v1/vms?limit=200").get("body") or {}
    return [item for item in listing.get("items", []) if item.get("name") == name]


def create_vm(name, profile="lean"):
    spec = {"name": name, "mode": "environment", "image": IMAGE, "resources": RESOURCES}
    if profile == "full":  # the catalog's full runtime: 2 vCPU, 1024 MiB, 8192 MiB
        spec = {"name": name, "mode": "environment", "image": FULL_IMAGE}
    reply = api("POST", "/v1/vms", spec, key=str(uuid.uuid4()))
    op = operation((reply.get("body") or {}).get("operationId"))
    vms = find_vm(name)
    return vms[0]["id"] if vms else None, op


def start_vm(vm_id):
    reply = api("POST", f"/v1/vms/{vm_id}/start", {}, key=str(uuid.uuid4()))
    operation((reply.get("body") or {}).get("operationId"))
    return wait_state(vm_id, ("Running",), 300)


def current_run(vm_id):
    body = vm_view(vm_id).get("body") or {}
    return (body.get("vm") or body).get("currentRunId")


def remove_vm(vm_id):
    """Stop (if running) and remove, through the API."""
    if not vm_id:
        return
    status, state = vm_state(vm_id)
    if status == 404:
        return
    if state not in ("Stopped", "Failed", "Created"):
        reply = api("POST", f"/v1/vms/{vm_id}/stop", {}, key=str(uuid.uuid4()))
        operation((reply.get("body") or {}).get("operationId"), 120)
    reply = api("DELETE", f"/v1/vms/{vm_id}", key=str(uuid.uuid4()))
    if (reply.get("body") or {}).get("operationId"):
        operation(reply["body"]["operationId"], 120)
    wait(lambda: vm_state(vm_id)[0] == 404, 60)


def processes():
    """Every live process of this run's manager tree, with its start identity."""
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(" ")
        if RUN in command and "s04a1_driver" not in command and "launchctl" not in command:
            entry = {"pid": int(pid), "command": command[:400]}
            if "--run-dir" in command:
                tail = command.split("--run-dir", 1)[1].split()[0]
                entry["kind"], entry["runId"] = "worker", os.path.basename(tail.rstrip("/"))
            elif "KoalaNet.app" in command:
                entry["kind"] = "network-helper"
            elif "KoalaImageExtractor.app" in command:
                entry["kind"] = "extractor"
            elif "koala-manager" in command:
                entry["kind"] = "manager"
            else:
                entry["kind"] = "other"
            found.append(entry)
    if found:
        identities = subprocess.run([IDENTITY] + [str(e["pid"]) for e in found], capture_output=True, text=True).stdout
        known = dict(line.split(" ", 1) for line in identities.splitlines() if " " in line)
        for entry in found:
            entry["identity"] = known.get(str(entry["pid"]), "unknown")
    return found


def store(key, vm_ids):
    """The rows that decide ownership, read-only."""
    database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=10)
    database.row_factory = sqlite3.Row

    def rows(query, args=()):
        return [dict(row) for row in database.execute(query, args)]
    marks = ",".join("?" * len(vm_ids)) or "''"
    snapshot = {
        "integrity": [row[0] for row in database.execute("PRAGMA integrity_check")],
        "foreignKeys": rows("PRAGMA foreign_key_check"),
        "keys": rows("SELECT scope, operation_id FROM idempotency_keys WHERE key = ?", (key,)),
        "liveRuns": rows("SELECT id, vm_id, owner_pid, owner_start_identity FROM runs "
                         "WHERE termination_confirmed_at IS NULL"),
        "runs": rows(f"SELECT id, vm_id, owner_pid, owner_start_identity, termination_confirmed_at FROM runs "
                     f"WHERE vm_id IN ({marks})", vm_ids),
        "vms": rows(f"SELECT id, name, observed_state, deleted_at FROM vms WHERE id IN ({marks})", vm_ids),
        "leases": rows("SELECT l.run_id, l.released_at, r.termination_confirmed_at FROM leases l "
                       "JOIN runs r ON r.id = l.run_id"),
        "reservations": rows("SELECT v.run_id, v.kind, v.released_at, r.termination_confirmed_at FROM reservations v "
                             "JOIN runs r ON r.id = v.run_id"),
        "executions": rows(f"SELECT id, vm_id, run_id, operation_id, kind, state, reason, exit_code FROM executions "
                           f"WHERE vm_id IN ({marks})", vm_ids),
        "jobs": rows(f"SELECT operation_id, vm_id, run_id, execution_id, state FROM job_intents "
                     f"WHERE vm_id IN ({marks})", vm_ids),
        "cleanup": rows(f"SELECT vm_id, state, checkpoint FROM cleanup_intents WHERE vm_id IN ({marks})", vm_ids),
        "disks": rows(f"SELECT id, kind, vm_id, state, relative_path FROM disks WHERE vm_id IN ({marks})", vm_ids),
        "operations": rows(f"SELECT id, vm_id, kind, state, error_code FROM operations WHERE vm_id IN ({marks})", vm_ids),
        "diskOwners": rows("SELECT vm_id, relative_path FROM disks WHERE state <> 'deleted'"),
    }
    for disk in snapshot["disks"]:
        disk["fileExists"] = os.path.exists(os.path.join(STORAGE, disk["relative_path"]))
    database.close()
    return snapshot


def control_check(control):
    run_id = current_run(control["vm"])
    reply = api("POST", f"/v1/vms/{control['vm']}/executions",
                {"runId": run_id, "arguments": TRUE, "timeoutSeconds": 30}, key=str(uuid.uuid4()))
    execution_id = (reply.get("body") or {}).get("executionId")
    result = None
    if execution_id:
        def finished():
            nonlocal result
            result = api("GET", f"/v1/executions/{execution_id}").get("body") or {}
            return result.get("state") in ("completed", "failed")
        wait(finished, 60)
    workers = [p for p in processes() if p.get("kind") == "worker" and p.get("runId") == run_id]
    return {"runId": run_id, "workers": workers, "exec": result}


# --- S04A2A: workers, their markers and Virtualization processes -----------

def run_dir(run_id):
    return os.path.join(RUNTIME_ROOT, run_id)


def write_json(path, value):
    temporary = path + ".tmp"
    with open(temporary, "w") as handle:
        json.dump(value, handle)
    os.replace(temporary, path)


def worker_markers():
    """{run ID: marker} for every worker marker written so far."""
    found = {}
    for path in glob.glob(os.path.join(RUNTIME_ROOT, "*", "fault-marker.json")):
        try:
            found[os.path.basename(os.path.dirname(path))] = json.load(open(path))
        except (OSError, ValueError):
            pass  # being written
    return found


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def identity_of(pid):
    out = subprocess.run([IDENTITY, str(pid)], capture_output=True, text=True).stdout.split()
    return out[1] if len(out) == 2 and out[0] == str(pid) else None


def live_run(vm_id):
    database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=10)
    row = database.execute("SELECT id, owner_pid, owner_start_identity FROM runs "
                           "WHERE vm_id = ? AND termination_confirmed_at IS NULL", (vm_id,)).fetchone()
    database.close()
    return {"runId": row[0], "pid": row[1], "identity": row[2]} if row else None


def kill_verified(vm_id):
    """SIGKILL the VM's worker, only if the live PID's start identity is the
    store's for its run, read just before."""
    run = live_run(vm_id) or {}
    pid = run.get("pid")
    record = dict(run, liveIdentity=identity_of(pid) if pid else None, killed=False)
    if pid and record["liveIdentity"] and record["liveIdentity"] == run.get("identity"):
        os.kill(pid, signal.SIGKILL)
        record["killed"] = True
    return record


def vz_processes():
    """Every Virtualization VM process, with the VMs whose disks it holds."""
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    pids = [int(line.split()[0]) for line in out.splitlines() if "com.apple.Virtualization.VirtualMachine" in line]
    database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=10)
    # lsof names real paths (/tmp is /private/tmp).
    storage, run = os.path.realpath(STORAGE), os.path.realpath(RUN)
    owners = {os.path.join(storage, path): vm for vm, path in
              database.execute("SELECT vm_id, relative_path FROM disks")}
    database.close()
    found = []
    for pid in pids:
        names = subprocess.run(["lsof", "-Fn", "-p", str(pid)], capture_output=True, text=True).stdout
        files = [line[1:] for line in names.splitlines() if line.startswith("n") and line[1:].startswith(run)]
        found.append({"pid": pid, "files": len(files), "vmIds": sorted({owners[f] for f in files if f in owners})})
    return found


def serial_tail(vm_id, run_id, characters=6000):
    """The end of a run's serial console, from the log spool (diagnostics)."""
    if not (vm_id and run_id):
        return None
    reply = api("GET", f"/v1/vms/{vm_id}/logs?runId={run_id}&source=serial&limitBytes=1048576")
    entries = (reply.get("body") or {}).get("entries") if isinstance(reply.get("body"), dict) else None
    if not isinstance(entries, list):
        return {"unavailable": str(reply)[:300]}
    text = b"".join(base64.b64decode(e.get("data", "")) for e in entries if isinstance(e, dict))
    return text.decode(errors="replace")[-characters:]


def again(vm_id, crashed_run=None):
    """S04A2A: the recovered VM starts again and runs a command. If it
    doesn't, both runs' consoles are kept for diagnosis."""
    status, state = vm_state(vm_id)
    result = {"stateBefore": state}
    if status == 200 and state in ("Failed", "Stopped"):
        result["running"] = bool(start_vm(vm_id))
    else:
        result["running"] = state == "Running"
    run_id = current_run(vm_id) if result["running"] else None
    if result["running"]:
        reply = api("POST", f"/v1/vms/{vm_id}/executions",
                    {"runId": run_id, "arguments": TRUE, "timeoutSeconds": 30}, key=str(uuid.uuid4()))
        execution_id = (reply.get("body") or {}).get("executionId")
        view = {}
        if execution_id:
            def finished():
                nonlocal view
                view = api("GET", f"/v1/executions/{execution_id}").get("body") or {}
                return view.get("state") in ("completed", "failed")
            wait(finished, 60)
        result["exec"] = view
    if not (result["running"] and (result.get("exec") or {}).get("exitCode") == 0):
        result["serial"] = {"crashedRun": serial_tail(vm_id, crashed_run),
                            "newRun": serial_tail(vm_id, run_id)}
    return result


# --- S04A2B1: images and the extractor ---------------------------------------

def unique_reference(index):
    return f"{REGISTRY}/unique/{index}:v1"


def images_listed():
    body = api("GET", "/v1/images").get("body") or {}
    return sorted(item.get("reference") for item in body.get("items", []) if isinstance(item, dict))


def extractors():
    return [p for p in processes() if p.get("kind") == "extractor"]


def image_store():
    """What a crash can leave in the image store: staging and trash entries,
    and blobs that no artifact row names."""
    def names(*parts):
        try:
            return sorted(os.listdir(os.path.join(ARTIFACTS, *parts)))
        except FileNotFoundError:
            return None
    database = sqlite3.connect(f"file:{STATE_DB}?mode=ro", uri=True, timeout=10)
    recorded = {row[0] for row in database.execute("SELECT relative_path FROM artifacts")}
    database.close()
    return {
        "contentStaging": names(".staging"),
        "preparedStaging": names("prepared", ".staging"),
        "channels": names("prepared", ".staging", "channels"),
        "trash": names("prepared", ".trash"),
        "unrecordedContent": [n for n in names("blobs", "sha256") or [] if f"blobs/sha256/{n}" not in recorded],
        "unrecordedPrepared": [n for n in names("prepared", "blobs", "sha256") or []
                               if f"prepared/blobs/sha256/{n}" not in recorded],
    }


def run_exec(vm_id, arguments):
    reply = api("POST", f"/v1/vms/{vm_id}/executions",
                {"runId": current_run(vm_id), "arguments": arguments, "timeoutSeconds": 30}, key=str(uuid.uuid4()))
    execution_id = (reply.get("body") or {}).get("executionId")
    view = {}
    if execution_id:
        def finished():
            nonlocal view
            view = api("GET", f"/v1/executions/{execution_id}").get("body") or {}
            return view.get("state") in ("completed", "failed")
        wait(finished, 60)
    return view


def again_image(reference, name):
    """The image pulls again (a new key), and a VM made from it starts and
    reads its unique file."""
    result = {}
    reply = api("POST", "/v1/images/pull", {"reference": reference}, key=str(uuid.uuid4()))
    result["pull"] = operation(receipt_field(reply, "operationId"), 300)
    result["listed"] = reference in images_listed()
    spec = {"name": name, "mode": "environment", "resources": RESOURCES,
            "image": {"kind": "oci", "reference": reference, "platform": "linux/arm64"}}
    reply = api("POST", "/v1/vms", spec, key=str(uuid.uuid4()))
    result["create"] = operation(receipt_field(reply, "operationId"))
    found = find_vm(name)
    vm_id = found[0]["id"] if found else None
    result["running"] = bool(vm_id and start_vm(vm_id))
    if result["running"]:
        number = reference.rsplit("/", 1)[1].split(":")[0]
        result["exec"] = run_exec(vm_id, ["/bin/sh", "-c", f'read x < /koala-unique && test "$x" = {number}'])
    remove_vm(vm_id)
    return result


def orphan_check():
    """The real, signed extractor, its plan on a pipe this driver holds open
    (so it blocks reading it), started by a parent that exits after 4 s."""
    plan_read, plan_write = os.pipe()
    result = os.open(os.path.join(RUN, "orphan-result"), os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
    report_read, report_write = os.pipe()
    parent = os.fork()
    if parent == 0:
        try:
            os.close(plan_write)
            os.close(report_read)
            for descriptor in (plan_read, result):
                os.set_inheritable(descriptor, True)
            child = os.posix_spawn(EXTRACTOR, [EXTRACTOR, "inspect", str(plan_read), str(result)],
                                   {"PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"})
            os.write(report_write, str(child).encode())
            os.close(report_write)
            time.sleep(4)
        finally:
            os._exit(0)
    os.close(plan_read)
    os.close(report_write)
    os.close(result)
    child = int(os.read(report_read, 32) or b"0")
    os.close(report_read)
    time.sleep(3)
    record = {"pid": child, "parent": parent, "aliveWithParent": bool(child) and alive(child)}
    os.waitpid(parent, 0)
    started = time.time()
    record["goneAfterParent"] = bool(wait(lambda: not alive(child), 5, step=0.1))
    record["seconds"] = round(time.time() - started, 2)
    os.close(plan_write)
    if child and alive(child):
        os.kill(child, signal.SIGKILL)
    return record


def cli_case(index, point, record, control):
    """The real `koala image pull --wait` while POINT crashes the extractor
    (the manager stays up) or the manager (relaunched here, as launchd's
    KeepAlive would). The CLI's wait survives the restart."""
    reference = unique_reference(index)
    marker = os.path.join(MARKERS, f"{index:02d}.json")
    record["managerBefore"] = manager_pid()
    argv = [CLI, "--socket", SOCKET, "image", "pull", reference, "--wait", "--timeout", "300"]
    set_fault(point, marker)
    process = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    manager_point = not point.startswith("extractor.")
    record["crashed"] = bool(wait(lambda: os.path.exists(marker) and (not manager_point or manager_pid() is None),
                                  240))
    set_fault(None, "")
    record["marker"] = json.load(open(marker)) if os.path.exists(marker) else None
    record["managerAfterCrash"] = manager_pid()
    if manager_pid() is None:
        record["relaunched"] = bool(relaunch())
    try:
        out, err = process.communicate(timeout=360)
    except subprocess.TimeoutExpired:
        process.kill()
        out, err = process.communicate()
    record["cli"] = {"argv": ["koala"] + argv[1:], "exit": process.returncode, "stdout": out, "stderr": err}
    with open(os.path.join(EVIDENCE, f"cli-{index:02d}.txt"), "w") as handle:
        handle.write(f"$ koala image pull {reference} --wait --timeout 300   ({point})\n{err}{out}"
                     f"(exit status {process.returncode})\n")
    record["store"] = store("", [control["vm"]])
    record["processes"] = processes()
    record["control"] = control_check(control)
    record["ended"] = time.time()
    return record


# --- S04A2B2: koala cp and its host helper ----------------------------------

def tree_digest(path):
    """{relative path: kind and sha256} for a host tree, without following links."""
    if not os.path.lexists(path):
        return None
    result = {}
    for root, dirs, files in os.walk(path):
        for name in sorted(dirs + files):
            full = os.path.join(root, name)
            relative = os.path.relpath(full, path)
            if os.path.islink(full):
                result[relative] = "link"
            elif os.path.isdir(full):
                result[relative] = "dir"
            else:
                with open(full, "rb") as handle:
                    result[relative] = "file:" + hashlib.sha256(handle.read()).hexdigest()
    return result


def numbers(count):
    return "".join(f"{i}\n" for i in range(1, count + 1)).encode()


def host_source(index, big=False):
    """A host tree for a push: two files (and a large one to kill the CLI in)."""
    source = os.path.join(RUN, f"push-src-{index:02d}")
    os.makedirs(os.path.join(source, "sub"), exist_ok=True)
    with open(os.path.join(source, "a"), "wb") as handle:
        handle.write(numbers(50000))
    with open(os.path.join(source, "sub", "b"), "wb") as handle:
        handle.write(numbers(999))
    if big:
        with open(os.path.join(source, "big"), "wb") as handle:
            for _ in range(256):
                handle.write(os.urandom(1 << 20))
    return source


GUEST_TREE = (f"b={BUSYBOX}; $b mkdir -p /tmp/pull-src/sub && $b seq 1 50000 > /tmp/pull-src/a && "
              f"$b seq 1 999 > /tmp/pull-src/sub/b")


def guest_matches(vm_id, path, source):
    """The VM's PATH holds SOURCE's two files exactly (sha256 in the guest)."""
    want_a = hashlib.sha256(open(os.path.join(source, "a"), "rb").read()).hexdigest()
    want_b = hashlib.sha256(open(os.path.join(source, "sub", "b"), "rb").read()).hexdigest()
    script = (f"b={BUSYBOX}; [ \"$($b sha256sum {path}/a | $b cut -d' ' -f1)\" = {want_a} ] && "
              f"[ \"$($b sha256sum {path}/sub/b | $b cut -d' ' -f1)\" = {want_b} ]")
    return run_exec(vm_id, [BUSYBOX, "sh", "-c", script]).get("exitCode") == 0


def guest_state(vm_id, path):
    """Whether PATH exists in the VM, and whether any staging tree is beside it."""
    parent = os.path.dirname(path)
    exists = run_exec(vm_id, [BUSYBOX, "test", "-e", path]).get("exitCode") == 0
    staging = run_exec(vm_id, [BUSYBOX, "sh", "-c",
                               f"b={BUSYBOX}; $b ls -a {parent} | $b grep -q '^.koala-transfer-'"]).get("exitCode") == 0
    return {"exists": exists, "staging": staging}


def host_state(path, transfer_id):
    parent = os.path.dirname(path)
    records = sorted(n for n in (os.listdir(CLI_RECORDS) if os.path.isdir(CLI_RECORDS) else [])
                     if transfer_id and n.startswith(transfer_id))
    return {"tree": tree_digest(path),
            "staging": sorted(n for n in os.listdir(parent) if n.startswith(".koala-transfer-")),
            "records": records}


def helpers_alive():
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    return [line.strip() for line in out.splitlines() if TRANSFER_HELPER and TRANSFER_HELPER in line]


def run_cp(arguments, fault=None, kill_after_progress=False, timeout=120):
    """The real `koala cp`, as a person runs it; killed if still running at
    TIMEOUT (a hang), or with SIGKILL after its first progress line."""
    environment = {"HOME": CLI_HOME, "CFFIXED_USER_HOME": CLI_HOME, "PATH": "/usr/bin:/bin"}
    if fault:
        environment["KOALA_TRANSFER_FAULT"] = fault
    argv = [CLI, "--socket", SOCKET, "cp", "--transfer-helper", TRANSFER_HELPER] + arguments
    started = time.time()
    process = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment)
    lines, outputs, killed = [], [], {"value": False}

    def read_errors():
        for line in process.stderr:
            lines.append(line)
            if kill_after_progress and line.startswith("progress") and not killed["value"]:
                killed["value"] = True
                process.kill()  # this Popen's own child: its identity is certain

    def read_output():
        outputs.append(process.stdout.read())
    # Both streams on threads, so a CLI that never ends is cut off at TIMEOUT.
    readers = [threading.Thread(target=read_errors, daemon=True), threading.Thread(target=read_output, daemon=True)]
    for reader in readers:
        reader.start()
    try:
        process.wait(timeout=timeout)
        hung = False
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()
        hung = True
    for reader in readers:
        reader.join(5)
    out = "".join(outputs)
    stderr = "".join(lines)
    transfer = next((line.split()[1] for line in lines if line.startswith("transfer ")), None)
    return {"argv": ["koala"] + argv[1:], "fault": fault, "exit": process.returncode, "stdout": out,
            "stderr": stderr, "seconds": round(time.time() - started, 2), "hung": hung,
            "killed": killed["value"], "transferId": transfer}


def ledger(transfer_id, timeout=10):
    """The server's record of the transfer once terminal (or the last view)."""
    last = {}

    def terminal():
        nonlocal last
        last = api("GET", f"/v1/file-transfers/{transfer_id}").get("body") or {}
        return isinstance(last, dict) and last.get("state") in ("completed", "failed", "cancelled")
    if transfer_id:
        wait(terminal, timeout)
    return last


def user_records():
    """{name: mtime} in the user's own cli-transfers (None if absent)."""
    if not os.path.isdir(USER_RECORDS):
        return None
    return {n: os.lstat(os.path.join(USER_RECORDS, n)).st_mtime for n in sorted(os.listdir(USER_RECORDS))}


def transfer_case(index, case, record, control):
    scenario, point, expect = case["scenario"], case.get("point"), case.get("expect") or {}
    record["managerBefore"] = manager_pid()
    user_before = user_records()
    vm_id, _ = create_vm(record["name"])
    record["setupVM"] = vm_id
    record["setupRunning"] = bool(start_vm(vm_id))
    push = scenario in ("cp-push", "cp-kill-push")
    kill = scenario.startswith("cp-kill")
    if push:
        source = host_source(index, big=kill)
        guest_path = f"/tmp/push-{index:02d}"
        record["cp"] = run_cp([source, f"{vm_id}:{guest_path}"], fault=point, kill_after_progress=kill)
    else:
        record["guestTree"] = run_exec(vm_id, [BUSYBOX, "sh", "-c", GUEST_TREE + (
            f" && $b dd if=/dev/zero of=/tmp/pull-src/big bs=1048576 count=256 2>/dev/null" if kill else "")])
        destination = os.path.join(RUN, f"pull-dest-{index:02d}")
        arguments = []
        if expect.get("replace"):
            os.makedirs(destination, exist_ok=True)
            with open(os.path.join(destination, "old"), "w") as handle:
                handle.write("old\n")
            arguments = ["--replace"]
        record["before"] = tree_digest(destination)
        record["cp"] = run_cp(arguments + [f"{vm_id}:/tmp/pull-src", destination], fault=point,
                              kill_after_progress=kill)
    transfer_id = record["cp"].get("transferId")
    # A push whose CLI died ends after the server's grace period (120 s).
    record["ledger"] = ledger(transfer_id, timeout=200 if kill and push else 15)
    wait(lambda: not helpers_alive(), 10, step=0.2)
    record["helpersAfter"] = helpers_alive()
    if push:
        record["guest"] = guest_state(vm_id, guest_path)
        record["guestMatches"] = guest_matches(vm_id, guest_path, source) if record["guest"]["exists"] else False
        if expect.get("again"):
            record["again"] = run_cp([source, f"{vm_id}:{guest_path}"])
            record["againMatches"] = guest_matches(vm_id, guest_path, source)
    else:
        record["host"] = host_state(destination, transfer_id)
        expected = {"a": "file:" + hashlib.sha256(numbers(50000)).hexdigest(), "sub": "dir",
                    "sub/b": "file:" + hashlib.sha256(numbers(999)).hexdigest()}
        record["hostMatches"] = {k: v for k, v in (record["host"]["tree"] or {}).items() if k != "big"} == expected
    record["managerAfterCrash"] = manager_pid()
    record["userRecordsUnchanged"] = user_records() == user_before
    record["isolatedRecords"] = os.path.isdir(CLI_RECORDS)
    record["store"] = store("", [vm_id, control["vm"]])
    record["processes"] = processes()
    record["control"] = control_check(control)
    remove_vm(vm_id)
    record["ended"] = time.time()
    return record


# --- S04A2B3a: koala-net ------------------------------------------------------

HTTPD = (f"b={BUSYBOX}; $b mkdir -p /tmp/www && echo koala-net-ok > /tmp/www/index.html && "
         f"$b httpd -p 8080 -h /tmp/www")


def free_port():
    probe = socket.socket()
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


def network_spec(port):
    return {"internet": False, "allow": [],
            "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": port, "guestPort": 8080}]}


def listening(port):
    """Whether anything accepts on 127.0.0.1:PORT."""
    probe = socket.socket()
    probe.settimeout(2)
    try:
        probe.connect(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        probe.close()


def serves(port, timeout=30):
    """Whether 127.0.0.1:PORT answers with the guest's page."""
    def once():
        try:
            probe = socket.create_connection(("127.0.0.1", port), timeout=3)
            probe.sendall(b"GET / HTTP/1.0\r\nHost: x\r\n\r\n")
            data = b""
            while True:
                chunk = probe.recv(4096)
                if not chunk:
                    break
                data += chunk
            probe.close()
            return b"koala-net-ok" in data
        except OSError:
            return False
    return bool(wait(once, timeout, step=1))


def raw_get(path, timeout=5):
    """What a GET returns within TIMEOUT (the events stream stays open)."""
    try:
        connection = UnixConnection(SOCKET, timeout)
        connection.request("GET", path)
        response = connection.getresponse()
        data = b""
        try:
            while True:
                chunk = response.read1(65536)
                if not chunk:
                    break
                data += chunk
        except (socket.timeout, TimeoutError):
            pass
        connection.close()
        return data.decode(errors="replace")
    except Exception as error:
        return f"error: {error}"


def zombies():
    """Zombie children of this run's manager (a helper never reaped)."""
    manager = manager_pid()
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,stat=,comm="], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4 and manager and int(parts[1]) == manager and "Z" in parts[2]:
            found.append(line.strip())
    return found


def helper_lines(point):
    """The helper's own diagnostics lines naming POINT."""
    pattern = os.path.join(config["stateRoot"], "network-diagnostics", "*.stderr.log")
    found = []
    for path in glob.glob(pattern):
        try:
            for line in open(path, errors="replace"):
                if f"fault point {point}" in line:
                    found.append(line.strip())
        except OSError:
            pass
    return found


def start_and_serve(vm_id, port):
    running = bool(start_vm(vm_id))
    if running:
        run_exec(vm_id, [BUSYBOX, "sh", "-c", HTTPD])
    return {"running": running, "serves": running and serves(port)}


def net_case(index, case, record, control):
    point = case["point"]
    trigger, then = case.get("trigger", "start"), case.get("then")
    port = free_port()
    record.update(port=port, managerBefore=manager_pid(), trigger=trigger, then=then)
    reply = api("POST", "/v1/vms", {"name": record["name"], "mode": "environment", "image": IMAGE,
                                    "resources": RESOURCES, "network": network_spec(port)}, key=str(uuid.uuid4()))
    record["create"] = operation(receipt_field(reply, "operationId"))
    found = find_vm(record["name"])
    vm_id = found[0]["id"] if found else None
    record["setupVM"] = vm_id
    marker = os.path.join(MARKERS, f"{index:02d}.json")
    if trigger == "start":
        set_fault(point, marker)
        reply = api("POST", f"/v1/vms/{vm_id}/start", {}, key=str(uuid.uuid4()))
        record["start"] = operation(receipt_field(reply, "operationId"), 180)
        set_fault(None, "")
        wait_state(vm_id, ("Running", "Failed", "Degraded", "Stopped"), 60)
        # `net.ready` may race the confinement check: let a late loss land.
        time.sleep(6)
    else:
        # The point is handed over when the helper is spawned, so it is armed
        # before the start; the first accepted connection then crashes it
        # (a probe of the port beforehand would be that connection).
        set_fault(point, marker)
        running = bool(start_vm(vm_id))
        set_fault(None, "")
        if running:
            run_exec(vm_id, [BUSYBOX, "sh", "-c", HTTPD])
        record["before"] = {"running": running}
        record["connected"] = listening(port)
        record["degradedSeen"] = bool(wait(lambda: vm_state(vm_id)[1] == "Degraded", 30))
        set_fault(None, "")
    record["marker"] = json.load(open(marker)) if os.path.exists(marker) else None
    record["helperLines"] = helper_lines(point)
    record["afterLoss"] = {"state": vm_state(vm_id)[1], "view": vm_view(vm_id), "listening": listening(port),
                           "events": raw_get(f"/v1/events?vmId={vm_id}")[-4000:]}
    if record["afterLoss"]["state"] in ("Running", "Degraded"):
        record["afterLoss"]["exec"] = run_exec(vm_id, TRUE)
    record["afterLoss"]["liveRun"] = live_run(vm_id)
    record["afterLoss"]["workers"] = [p for p in processes() if p.get("kind") == "worker"
                                      and p.get("runId") != current_run(control["vm"])]
    record["afterLoss"]["vz"] = [v for v in vz_processes() if vm_id in (v.get("vmIds") or [])]
    record["zombies"] = zombies()
    record["managerAfterCrash"] = manager_pid()
    if then == "restart-manager":
        subprocess.run(["launchctl", "kickstart", "-k", SERVICE], capture_output=True)
        record["managerRestarted"] = bool(wait_api())
        record["recovered"] = {"running": bool(wait_state(vm_id, ("Running",), 60))}
        record["recovered"]["serves"] = record["recovered"]["running"] and serves(port)
    else:
        if vm_state(vm_id)[1] in ("Running", "Degraded"):
            reply = api("POST", f"/v1/vms/{vm_id}/stop", {}, key=str(uuid.uuid4()))
            operation(receipt_field(reply, "operationId"), 120)
            wait_state(vm_id, ("Stopped", "Failed"), 60)
        record["recovered"] = start_and_serve(vm_id, port)
    live = {row["vm_id"] for row in store("", [vm_id, control["vm"]])["liveRuns"]}
    states = {v: vm_state(v)[1] for v in live}
    record["helpers"] = {"running": sum(1 for s in states.values() if s == "Running"),
                         "count": sum(1 for p in processes() if p.get("kind") == "network-helper")}
    record["zombiesAfter"] = zombies()
    record["controlServes"] = serves(control["port"]) if control.get("port") else None
    record["store"] = store("", [vm_id, control["vm"]])
    record["processes"] = processes()
    record["control"] = control_check(control)
    remove_vm(vm_id)
    record["ended"] = time.time()
    return record


# --- S04A2B3b: koala-broker ---------------------------------------------------

BROKER_POLICY = "s04a-none"
BROKER_LOG = os.path.join(config["stateRoot"], "broker", "broker.stderr.log")


def broker_network():
    return {"internet": False, "publish": [],
            "allow": [{"kind": "broker", "name": "openai", "policy": BROKER_POLICY}]}


def broker_call(vm_id, marker):
    """A guest call through the broker; true only if the upstream's echo of
    MARKER came back."""
    script = (f"b={BUSYBOX}; $b wget -q -T 8 -O - --header 'Content-Type: application/json' "
              f"--post-data '{{\"model\":\"model-a\",\"marker\":\"{marker}\"}}' "
              f"http://openai.broker.koala.internal/v1/chat/completions | $b grep -q 'echo:{marker}'")
    return run_exec(vm_id, [BUSYBOX, "sh", "-c", script]).get("exitCode") == 0


def calls_recover(vm_id, marker, timeout=20):
    """Seconds until a guest call works again, or None."""
    started = time.time()
    if wait(lambda: broker_call(vm_id, marker), timeout, step=1):
        return round(time.time() - started, 1)
    return None


def brokers():
    return [p for p in processes() if "KoalaBroker.app" in p.get("command", "")]


def broker_lines(point):
    try:
        return [line.strip() for line in open(BROKER_LOG, errors="replace") if f"fault point {point}" in line]
    except OSError:
        return []


def broker_case(index, case, record, control):
    point, trigger = case["point"], case["trigger"]
    record.update(managerBefore=manager_pid(), trigger=trigger)
    reply = api("POST", "/v1/vms", {"name": record["name"], "mode": "environment", "image": IMAGE,
                                    "resources": RESOURCES, "network": broker_network()}, key=str(uuid.uuid4()))
    record["create"] = operation(receipt_field(reply, "operationId"))
    found = find_vm(record["name"])
    vm_id = found[0]["id"] if found else None
    record["setupVM"] = vm_id
    marker = os.path.join(MARKERS, f"{index:02d}.json")
    if trigger == "start":
        # The supervisor delivers the point before the attach.
        set_fault(point, marker)
        record["started"] = bool(start_vm(vm_id))
        set_fault(None, "")
        record["state"] = vm_state(vm_id)[1]
        record["recovered"] = calls_recover(vm_id, "after") if record["started"] else None
    else:
        record["started"] = bool(start_vm(vm_id))
        record["before"] = broker_call(vm_id, "before")
        set_fault(point, marker)
        record["delivered"] = raw_get("/v1/broker/status")[:200]  # hands the point to the running broker
        set_fault(None, "")
        if trigger == "stop":
            reply = api("POST", f"/v1/vms/{vm_id}/stop", {}, key=str(uuid.uuid4()))
            record["stop"] = operation(receipt_field(reply, "operationId"), 120)
            record["state"] = vm_state(vm_id)[1]
        else:
            record["crashCall"] = broker_call(vm_id, "crash")
            if trigger == "call-then-credential":
                # A credential check restarts a dead broker at once, before the
                # supervisor's own check does (the status route doesn't). It
                # only asks whether a made-up name exists: no Keychain item.
                record["credentialAfter"] = raw_get("/v1/broker/credentials/s04a-probe-missing")[:200]
            record["state"] = vm_state(vm_id)[1]
            record["recovered"] = calls_recover(vm_id, "after")
    record["marker"] = json.load(open(marker)) if os.path.exists(marker) else None
    record["brokerLines"] = broker_lines(point)
    record["controlRecovered"] = calls_recover(control["vm"], f"control{index}")
    record["zombies"] = zombies()
    record["brokers"] = [p["pid"] for p in brokers()]
    record["managerAfterCrash"] = manager_pid()
    record["store"] = store("", [vm_id, control["vm"]])
    record["processes"] = processes()
    record["control"] = control_check(control)
    remove_vm(vm_id)
    record["ended"] = time.time()
    return record


# --- The scenarios ----------------------------------------------------------

def scenario_request(scenario, name, vm_id, run_id, image=None):
    if scenario == "pull":
        return "POST", "/v1/images/pull", {"reference": image["reference"]}
    if scenario == "create":
        return "POST", "/v1/vms", {"name": name, "mode": "environment", "image": image or IMAGE,
                                   "resources": RESOURCES}
    if scenario == "start":
        return "POST", f"/v1/vms/{vm_id}/start", {}
    if scenario == "stop":
        return "POST", f"/v1/vms/{vm_id}/stop", {}
    if scenario == "exec":
        return "POST", f"/v1/vms/{vm_id}/executions", {
            "runId": run_id, "arguments": ["/bin/sh", "-c", "sleep 2; echo done"], "timeoutSeconds": 60}
    if scenario in ("job", "cleanup"):
        return "POST", "/v1/jobs", {"name": name, "mode": "job", "image": IMAGE, "resources": RESOURCES,
                                     "process": {"arguments": ["/bin/sh", "-c", "echo job-ok"]}}
    raise ValueError(scenario)


def receipt_field(reply, field):
    body = reply.get("body")
    return body.get(field) if isinstance(body, dict) else None


def run_case(index, case, control):
    point, scenario, profile = case.get("point"), case["scenario"], case.get("profile", "lean")
    worker_point = bool(point) and point.startswith("worker.")
    extractor_point = bool(point) and point.startswith("extractor.")
    name = f"s04a1-{index:02d}"
    record = {"index": index, "point": point, "scenario": scenario, "profile": profile, "name": name,
              "expect": case.get("expect"), "started": time.time()}
    set_fault(None, "")
    if scenario == "cli-pull":
        return cli_case(index, point, record, control)
    if scenario.startswith("cp-"):
        return transfer_case(index, case, record, control)
    if scenario == "net":
        return net_case(index, case, record, control)
    if scenario == "broker":
        return broker_case(index, case, record, control)
    if scenario == "extractor-orphan":
        record["orphan"] = orphan_check()
        record["store"] = store("", [control["vm"]])
        record["processes"] = processes()
        record["control"] = control_check(control)
        record["ended"] = time.time()
        return record
    # S04A2B1: a new image for each image case (pull, or a create at an extractor point).
    image_case = scenario == "pull" or extractor_point
    image = {"kind": "oci", "reference": unique_reference(index), "platform": "linux/arm64"} if image_case else None
    vm_id = run_id = None
    if scenario in ("start", "stop", "exec", "idle-kill", "manager-restart"):
        vm_id, _ = create_vm(name, profile)
        record["setupVM"] = vm_id
        if scenario != "start":
            record["setupRunning"] = bool(start_vm(vm_id))
            run_id = current_run(vm_id)
    record["managerBefore"] = manager_pid()
    method = path = body = None
    key = str(uuid.uuid4())
    if scenario not in ("idle-kill", "manager-restart"):
        method, path, body = scenario_request(scenario, name, vm_id, run_id, image)
        record.update(key=key, request={"method": method, "path": path, "body": body})
    # Arm the point.
    marker = os.path.join(MARKERS, f"{index:02d}.json")
    earlier = set(worker_markers())
    if worker_point and scenario == "start":
        set_fault(point, "fault-marker.json")  # the manager hands it to the new run
    elif worker_point:
        write_json(os.path.join(run_dir(run_id), "fault.json"), {"point": point, "marker": "fault-marker.json"})
    elif point:
        set_fault(point, marker)
    # Act.
    if scenario == "idle-kill":
        record["kill"] = kill_verified(vm_id)
    elif scenario == "manager-restart":
        subprocess.run(["launchctl", "kickstart", "-k", SERVICE], capture_output=True)
        record["managerRestarted"] = bool(wait_api())
    else:
        record["first"] = api(method, path, body, key=key)
    first = record.get("first") or {}
    # Wait for the injected crash. A client would keep asking about its
    # request; that also drives work done on reads (an execution's result).
    nudge = None
    if receipt_field(first, "executionId"):
        nudge = f"/v1/executions/{receipt_field(first, 'executionId')}"
    elif receipt_field(first, "operationId"):
        nudge = f"/v1/operations/{receipt_field(first, 'operationId')}"

    def fired():
        view = (api("GET", nudge, timeout=5).get("body") if nudge else None) or {}
        if extractor_point:  # the manager claims the marker when its extractor exits there
            return os.path.exists(marker) and isinstance(view, dict) \
                and view.get("state") in ("succeeded", "failed", "cancelled")
        if worker_point:
            new = {run: m for run, m in worker_markers().items() if run not in earlier}
            return bool(new) and all(not alive(m.get("pid", 0)) for m in new.values())
        if scenario == "idle-kill":
            return record["kill"]["killed"] and not alive(record["kill"]["pid"])
        return os.path.exists(marker) and manager_pid() is None
    record["crashed"] = bool(wait(fired, 240, step=0.5 if worker_point else 1))
    set_fault(None, "")
    if worker_point:
        new = {run: m for run, m in worker_markers().items() if run not in earlier}
        record["markerRuns"] = sorted(new)
        record["marker"] = next(iter(new.values()), None)
    elif point:
        record["marker"] = json.load(open(marker)) if os.path.exists(marker) else None
    record["managerAfterCrash"] = manager_pid()
    if image_case:
        record["imageStoreAtCrash"] = image_store()
        record["extractorsAtCrash"] = extractors()
    if manager_pid() is None:
        record["relaunched"] = bool(relaunch())
    if image_case:  # an orphaned extractor exits by itself
        wait(lambda: not extractors(), 10, step=0.2)
        record["extractorsAfter"] = extractors()
    # The same request, the same key.
    if method:
        record["replay"] = api(method, path, body, key=key)
    replay = record.get("replay") or {}
    op_id = receipt_field(replay, "operationId") or receipt_field(first, "operationId")
    execution_id = receipt_field(replay, "executionId") or receipt_field(first, "executionId")
    record["operation"] = operation(op_id) if op_id else None
    vm_ids = [v for v in [vm_id] if v]
    expected = (case.get("expect") or {}).get("vm")
    if scenario == "create":
        vm_ids = [v["id"] for v in find_vm(name)]
        record["vmsNamed"] = len(vm_ids)
    elif scenario == "exec":
        def terminal():
            view = api("GET", f"/v1/executions/{execution_id}").get("body") or {}
            return view if view.get("state") in ("completed", "failed") else None
        record["execution"] = wait(terminal, 180) if execution_id else None
        if expected:
            record["settled"] = bool(wait_state(vm_id, (expected,), 120))
    elif scenario in ("start", "stop", "idle-kill", "manager-restart"):
        allowed = (expected,) if expected else (
            ("Running", "Stopped", "Failed") if scenario == "start" else ("Stopped",))
        record["settled"] = bool(wait_state(vm_id, allowed, 300 if not expected else 120))
    elif scenario in ("job", "cleanup"):
        job_vm = receipt_field(replay, "vmId") or receipt_field(first, "vmId")
        if job_vm:
            vm_ids = [job_vm]
            record["jobVM"] = job_vm
            record["vmGone"] = bool(wait(lambda: vm_state(job_vm)[0] == 404 or vm_state(job_vm)[1] == "Deleted", 300))
    if image_case:
        record["imageStore"] = image_store()
        record["imagesListed"] = images_listed()
    record["vmViews"] = {v: vm_view(v) for v in vm_ids}
    time.sleep(2)  # let the last checkpoint land before reading the store
    record["store"] = store(key, vm_ids + [control["vm"]])
    record["processes"] = processes()
    record["vz"] = vz_processes()
    record["control"] = control_check(control)
    if image_case:
        record["againImage"] = again_image(image["reference"], f"{name}-again")
    elif profile == "full" or case.get("expect"):
        record["again"] = again(vm_id, run_id or next(iter(record.get("markerRuns") or []), None)) if vm_id else None
    for v in vm_ids:
        remove_vm(v)
    record["afterCleanup"] = {"processes": processes(), "store": store(key, vm_ids), "vz": vz_processes()}
    record["ended"] = time.time()
    return record


def main():
    manifest = json.load(open(MANIFEST))
    assert wait_api(), "the manager isn't answering"
    pull = api("POST", "/v1/images/pull", {"reference": IMAGE["reference"]}, key=str(uuid.uuid4()))
    pulled = operation(receipt_field(pull, "operationId"), 900)
    control = {"vm": None}
    # Admission can refuse while macOS reports a memory-pressure warning (other
    # apps' VMs, swap); retry the control VM for about 5 minutes, and stop the
    # run if it never comes up.
    control_running = False
    attempts = []
    net_manifest = any(c["scenario"] == "net" for c in manifest["cases"])
    broker_manifest = any(c["scenario"] == "broker" for c in manifest["cases"])
    if net_manifest:  # S04A2B3a: the control VM serves a published port too
        control["port"] = free_port()
    for attempt in range(10):
        if not control["vm"]:
            if net_manifest or broker_manifest:  # S04A2B3b: or is granted the broker
                network = network_spec(control["port"]) if net_manifest else broker_network()
                reply = api("POST", "/v1/vms", {"name": "s04a1-control", "mode": "environment", "image": IMAGE,
                                                "resources": RESOURCES, "network": network},
                            key=str(uuid.uuid4()))
                created = operation(receipt_field(reply, "operationId"))
                found = find_vm("s04a1-control")
                control["vm"] = found[0]["id"] if found else None
            else:
                control["vm"], created = create_vm("s04a1-control")
            attempts.append({"create": (created or {}).get("state"), "error": (created or {}).get("errorCode")})
        if control["vm"]:
            control_running = bool(start_vm(control["vm"]))
        if control_running:
            if net_manifest:
                run_exec(control["vm"], [BUSYBOX, "sh", "-c", HTTPD])
                control["serves"] = serves(control["port"])
            if broker_manifest:
                control["brokerCalls"] = calls_recover(control["vm"], "setup", 30) is not None
            break
        time.sleep(30)
    baseline = control_check(control) if control_running else {"runId": None, "workers": [], "exec": None}
    json.dump({"pull": pulled, "control": control, "controlRunning": control_running, "baseline": baseline,
               "controlAttempts": attempts},
              open(os.path.join(EVIDENCE, "setup.json"), "w"), indent=1)
    if not control_running:
        print("setup: the control VM did not start; no case was run", flush=True)
        return
    for index, case in enumerate(manifest["cases"]):
        if ONLY and case.get("point") not in ONLY and case["scenario"] not in ONLY:
            continue
        record = run_case(index, case, control)
        record["knownGap"] = case.get("knownGap")
        label = case.get("point") or case["scenario"]
        path = os.path.join(EVIDENCE, "cases", f"{index:02d}-{label}.json")
        json.dump(record, open(path, "w"), indent=1, default=str)
        print(f"{index:02d} {label} ({case.get('profile', 'lean')}): crashed={record.get('crashed')} "
              f"relaunched={record.get('relaunched')}", flush=True)
    final = {"control": control_check(control), "processes": processes()}
    remove_vm(control["vm"])
    final["afterControlRemoved"] = processes()
    json.dump(final, open(os.path.join(EVIDENCE, "final.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
