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

  s04a1_driver.py CONFIG LABEL EVIDENCE IDENTITY_TOOL MANIFEST [POINT...]

Each case is written to EVIDENCE/cases/NN-POINT.json."""
import http.client
import json
import os
import socket
import sqlite3
import subprocess
import sys
import time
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
RESOURCES = {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024}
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


def create_vm(name):
    reply = api("POST", "/v1/vms", {"name": name, "mode": "environment", "image": IMAGE, "resources": RESOURCES},
                key=str(uuid.uuid4()))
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
    }
    for disk in snapshot["disks"]:
        disk["fileExists"] = os.path.exists(os.path.join(STORAGE, disk["relative_path"]))
    database.close()
    return snapshot


def control_check(control):
    run_id = current_run(control["vm"])
    reply = api("POST", f"/v1/vms/{control['vm']}/executions",
                {"runId": run_id, "arguments": ["/bin/true"], "timeoutSeconds": 30}, key=str(uuid.uuid4()))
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


# --- The scenarios ----------------------------------------------------------

def scenario_request(scenario, name, vm_id, run_id):
    if scenario == "create":
        return "POST", "/v1/vms", {"name": name, "mode": "environment", "image": IMAGE, "resources": RESOURCES}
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


def run_case(index, point, scenario, control):
    name = f"s04a1-{index:02d}"
    record = {"index": index, "point": point, "scenario": scenario, "name": name, "started": time.time()}
    set_fault(None, "")
    vm_id = run_id = None
    if scenario in ("start", "stop", "exec"):
        vm_id, _ = create_vm(name)
        record["setupVM"] = vm_id
        if scenario in ("stop", "exec"):
            record["setupRunning"] = bool(start_vm(vm_id))
            run_id = current_run(vm_id)
    method, path, body = scenario_request(scenario, name, vm_id, run_id)
    key = str(uuid.uuid4())
    marker = os.path.join(MARKERS, f"{index:02d}.json")
    record.update(key=key, request={"method": method, "path": path, "body": body})
    set_fault(point, marker)
    record["first"] = first = api(method, path, body, key=key)
    # Wait for the injected crash. A client would keep asking about its
    # request; that also drives work done on reads (an execution's result).
    nudge = None
    if receipt_field(first, "executionId"):
        nudge = f"/v1/executions/{receipt_field(first, 'executionId')}"
    elif receipt_field(first, "operationId"):
        nudge = f"/v1/operations/{receipt_field(first, 'operationId')}"

    def crashed():
        if nudge:
            api("GET", nudge, timeout=5)
        return os.path.exists(marker) and manager_pid() is None
    record["crashed"] = bool(wait(crashed, 240, step=1))
    set_fault(None, "")
    record["marker"] = json.load(open(marker)) if os.path.exists(marker) else None
    record["managerAfterCrash"] = manager_pid()
    if manager_pid() is None:
        record["relaunched"] = bool(relaunch())
    # The same request, the same key.
    record["replay"] = replay = api(method, path, body, key=key)
    op_id = receipt_field(replay, "operationId") or receipt_field(first, "operationId")
    execution_id = receipt_field(replay, "executionId") or receipt_field(first, "executionId")
    record["operation"] = operation(op_id) if op_id else None
    vm_ids = [v for v in [vm_id] if v]
    if scenario == "create":
        vm_ids = [v["id"] for v in find_vm(name)]
        record["vmsNamed"] = len(vm_ids)
    elif scenario in ("start", "stop"):
        allowed = ("Running", "Stopped", "Failed") if scenario == "start" else ("Stopped",)
        record["settled"] = bool(wait_state(vm_id, allowed, 300))
    elif scenario == "exec":
        def terminal():
            view = api("GET", f"/v1/executions/{execution_id}").get("body") or {}
            return view if view.get("state") in ("completed", "failed") else None
        record["execution"] = wait(terminal, 180) if execution_id else None
    elif scenario in ("job", "cleanup"):
        job_vm = receipt_field(replay, "vmId") or receipt_field(first, "vmId")
        if job_vm:
            vm_ids = [job_vm]
            record["jobVM"] = job_vm
            record["vmGone"] = bool(wait(lambda: vm_state(job_vm)[0] == 404 or vm_state(job_vm)[1] == "Deleted", 300))
    record["vmViews"] = {v: vm_view(v) for v in vm_ids}
    time.sleep(2)  # let the last checkpoint land before reading the store
    record["store"] = store(key, vm_ids + [control["vm"]])
    record["processes"] = processes()
    record["control"] = control_check(control)
    for v in vm_ids:
        remove_vm(v)
    record["afterCleanup"] = {"processes": processes(), "store": store(key, vm_ids)}
    record["ended"] = time.time()
    return record


def main():
    manifest = json.load(open(MANIFEST))
    assert wait_api(), "the manager isn't answering"
    pull = api("POST", "/v1/images/pull", {"reference": IMAGE["reference"]}, key=str(uuid.uuid4()))
    pulled = operation(receipt_field(pull, "operationId"), 900)
    control = {"vm": None}
    control["vm"], _ = create_vm("s04a1-control")
    control_running = bool(start_vm(control["vm"]))
    baseline = control_check(control)
    json.dump({"pull": pulled, "control": control, "controlRunning": control_running, "baseline": baseline},
              open(os.path.join(EVIDENCE, "setup.json"), "w"), indent=1)
    for index, case in enumerate(manifest["cases"]):
        if ONLY and case["point"] not in ONLY:
            continue
        record = run_case(index, case["point"], case["scenario"], control)
        record["knownGap"] = case.get("knownGap")
        path = os.path.join(EVIDENCE, "cases", f"{index:02d}-{case['point']}.json")
        json.dump(record, open(path, "w"), indent=1, default=str)
        print(f"{index:02d} {case['point']}: crashed={record['crashed']} relaunched={record.get('relaunched')}",
              flush=True)
    final = {"control": control_check(control), "processes": processes()}
    remove_vm(control["vm"])
    final["afterControlRemoved"] = processes()
    json.dump(final, open(os.path.join(EVIDENCE, "final.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
