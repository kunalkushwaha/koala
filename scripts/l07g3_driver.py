#!/usr/bin/env python3
"""L07G3: the crash cases on Linux, run as the user inside test-l07g3.sh's
container, against the fault-built manager under systemd, with the real CLI.
For each case of the manifest:

  1. a fresh lean VM from the registry's busybox, running unless the case
     starts it;
  2. the point armed: a manager point in the manager's fault file (the
     service's KOALA_FAULT_FILE); a worker point the same way at a start
     (the manager hands it to the worker's run directory), or in the run
     directory's fault.json for a running VM;
  3. the trigger: the scenario's command, or SIGKILL of the supervisor
     (idle-kill), of cloud-hypervisor (ch-kill) or of the manager
     (manager-kill), or a manager restart (manager-restart);
  4. for a manager point: the marker and the manager gone; the service is
     started again and the same command run again; after manager-kill the
     service is started again;
  5. settled, then checked: the VM's state and failure code, an
     execution's result, and the processes (a Running VM has exactly one
     cloud-hypervisor; any other has nothing naming a hypervisor directory);
  6. recovery: started again if not running, and a command run;
  7. stop and rm: nothing left.

Writes one JSON record per case into OUT/cases.jsonl, and the checks into
OUT/checks.jsonl ({"case", "label", "ok", "detail"}).

  l07g3_driver.py MANIFEST OUT       (L07G3_ONLY=REGEX: only the matching cases)
"""
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
K = f"{HOME}/payload/bin/koala"
IMAGE = open(f"{HOME}/registry").read().strip() + "/tools/busybox:v1"
FAULT = f"{HOME}/fault"
SOCKET = os.environ["XDG_RUNTIME_DIR"] + "/koala/manager.sock"
MANAGER_POINTS = ("start.", "stop.", "termination.", "exec.")
# The workers' run directories (the manager's runtimeRoot, under
# XDG_RUNTIME_DIR on Linux).
RUNTIME_ROOT = json.load(open(sorted(glob.glob(f"{HOME}/.config/**/manager.json", recursive=True)
                                     + glob.glob(f"{HOME}/.local/**/manager.json", recursive=True))[0]))["runtimeRoot"]


def koala(*args, timeout=300):
    try:
        done = subprocess.run([K, *args], capture_output=True, text=True, timeout=timeout)
        return done.returncode, done.stdout + done.stderr
    except subprocess.TimeoutExpired as error:
        return -1, f"timed out after {timeout} s: {error}"


def systemctl(*args):
    return subprocess.run(["systemctl", "--user", *args], capture_output=True, text=True)


def manager_pid():
    value = systemctl("show", "-p", "MainPID", "--value", "koala-manager.service").stdout.strip()
    return int(value or 0)


def manager_active():
    return systemctl("is-active", "--quiet", "koala-manager.service").returncode == 0


def manager_up():
    systemctl("start", "koala-manager.service")
    for _ in range(150):
        if os.path.exists(SOCKET) and koala("list", timeout=20)[0] == 0:
            return True
        time.sleep(0.2)
    return False


def wait(predicate, seconds):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.5)
    return predicate()


def view(vm):
    code, out = koala("inspect", vm, "--json", timeout=30)
    try:
        body = json.loads(out)
    except ValueError:
        return {}
    return body.get("vm", body) if isinstance(body, dict) else {}


def processes():
    found = []
    for name in os.listdir("/proc"):
        if not name.isdigit() or int(name) == os.getpid():
            continue
        try:
            exe = os.readlink(f"/proc/{name}/exe")
            line = open(f"/proc/{name}/cmdline", "rb").read().replace(b"\0", b" ").decode(errors="replace")
            state = open(f"/proc/{name}/stat").read().rsplit(")", 1)[1].split()[0]
        except OSError:
            continue
        if state != "Z":
            found.append({"pid": int(name), "exe": exe, "cmdline": line})
    return found


def hypervisors():
    return [p for p in processes() if p["exe"].endswith("/cloud-hypervisor")]


def naming_runs():
    return [p for p in processes() if re.search(r"/c/[0-9a-f]{8}/", p["cmdline"])]


def supervisors():
    return [p for p in processes() if p["exe"].endswith("/koala-confine") and "--profile" in p["cmdline"]]


def run_directory(run_id):
    path = os.path.join(RUNTIME_ROOT, run_id)
    return path if run_id and os.path.exists(os.path.join(path, "sandbox.sb")) else None


def write(path, value):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(descriptor, json.dumps(value).encode())
    os.close(descriptor)


def disarm():
    try:
        os.unlink(f"{FAULT}/fault.json")
    except FileNotFoundError:
        pass


def command(scenario, vm):
    if scenario == "start":
        return koala("start", vm, "--wait")
    if scenario == "stop":
        return koala("stop", vm, "--wait")
    return koala("exec", vm, "--", "/bin/sh", "-c", "echo exec-output")


def run_case(index, case, checks):
    scenario, point, expect = case["scenario"], case.get("point"), case.get("expect") or {}
    label = f"{index:02d} {point or scenario}"
    vm = f"g3-{index:02d}"
    record = {"case": label, "scenario": scenario, "point": point, "expect": expect}

    def check(ok, what, detail=""):
        checks.append({"case": label, "label": what, "ok": bool(ok), "detail": detail})

    record["create"] = koala("create", vm, "--image", IMAGE, "--mode", "environment",
                             "--cpus", "1", "--memory", "512", "--disk", "1024", "--wait")
    if scenario != "start":
        record["setupStart"] = koala("start", vm, "--wait")
    if record["create"][0] != 0 or (scenario != "start" and record["setupStart"][0] != 0):
        check(False, "the case's VM is ready", json.dumps(record)[-600:])
        return record
    manager_point = bool(point) and point.startswith(MANAGER_POINTS)
    marker = f"{FAULT}/marker-{index:02d}.json"
    if point and (manager_point or scenario == "start"):
        write(f"{FAULT}/fault.json", {"point": point, "marker": marker})
    elif point:
        run = run_directory(view(vm).get("currentRunId", ""))
        record["runDirectory"] = run
        if run:
            write(f"{run}/fault.json", {"point": point, "marker": "fault-marker.json"})

    # The trigger.
    if scenario in ("start", "stop", "exec"):
        record["trigger"] = command(scenario, vm)
    elif scenario == "idle-kill":
        targets = supervisors()
        record["trigger"] = [p["pid"] for p in targets]
        for p in targets:
            os.kill(p["pid"], signal.SIGKILL)
    elif scenario == "ch-kill":
        targets = hypervisors()
        record["trigger"] = [p["pid"] for p in targets]
        for p in targets:
            os.kill(p["pid"], signal.SIGKILL)
    elif scenario == "manager-kill":
        record["trigger"] = manager_pid()
        os.kill(record["trigger"], signal.SIGKILL)
        wait(lambda: not manager_active(), 30)
        record["managerUp"] = manager_up()
    elif scenario == "manager-restart":
        record["trigger"] = systemctl("restart", "koala-manager.service").returncode
        record["managerUp"] = manager_up()

    if manager_point:
        stopped = wait(lambda: not manager_active(), 60)
        check(os.path.exists(marker) and stopped, "the manager crashed at the point",
              f"marker {os.path.exists(marker)}, manager active {manager_active()}")
        disarm()
        record["managerUp"] = manager_up()
        check(record["managerUp"], "the manager is up again")
        record["retry"] = command(scenario, vm)
    else:
        disarm()
        if point:
            markers = glob.glob(f"{RUNTIME_ROOT}/*/fault-marker.json")
            record["markers"] = markers
            check(any(open(m).read().find(f'"point":"{point}"') >= 0 for m in markers),
                  "the worker crashed at the point", str(markers))
            for m in markers:
                os.unlink(m)
        elif scenario in ("idle-kill", "ch-kill"):
            check(record["trigger"], f"the {'supervisor' if scenario == 'idle-kill' else 'hypervisor'} was killed",
                  str(record["trigger"]))
        elif scenario in ("manager-kill", "manager-restart"):
            check(record.get("managerUp"), "the manager is up again")

    # Settled.
    wanted = expect.get("vm")
    state = wait(lambda: view(vm).get("observedState") if view(vm).get("observedState") == wanted else None, 150)
    current = view(vm)
    record["view"] = current
    check(current.get("observedState") == wanted, f"the VM is {wanted}",
          f"observed {current.get('observedState')}, lastFailure {current.get('lastFailure')}")
    if "code" in expect:
        code = (current.get("lastFailure") or {}).get("code")
        check(code == expect["code"], f"its failure code is {expect['code']}", f"observed {code}")
    if "execution" in expect:
        output = (record.get("trigger") or (0, ""))[1]
        found = re.search(r"execution ([0-9a-f-]{36})", output)
        execution = {}
        if found:
            code, out = koala("execution", "inspect", found.group(1), "--json", timeout=30)
            try:
                execution = json.loads(out)
                execution = execution.get("execution", execution)
            except ValueError:
                execution = {"raw": out}
        record["execution"] = execution
        wanted_execution = expect["execution"]
        observed = {key: execution.get(key) for key in wanted_execution}
        check(observed == wanted_execution, "the execution's result is as on macOS",
              f"observed {observed}")
    if current.get("observedState") == "Running":
        running = wait(lambda: len(hypervisors()) == 1, 10)
        check(running, "exactly one cloud-hypervisor runs for it", str([p["pid"] for p in hypervisors()]))
    else:
        left = wait(lambda: not naming_runs(), 15)
        check(left, "nothing of its run is left", str(naming_runs()))

    # Recovery.
    if current.get("observedState") != "Running":
        record["recoverStart"] = koala("start", vm, "--wait")
    record["recoverExec"] = koala("exec", vm, "--", "/bin/sh", "-c", "echo recovered")
    check(record["recoverExec"][0] == 0 and "recovered" in record["recoverExec"][1],
          "the VM starts again and runs a command", str(record.get("recoverStart")) + str(record["recoverExec"]))
    record["stop"] = koala("stop", vm, "--wait")
    record["rm"] = koala("rm", vm, "--wait")
    gone = wait(lambda: not naming_runs(), 15)
    check(record["rm"][0] == 0 and gone, "stopped and removed, nothing left",
          f"rm {record['rm']}, left {naming_runs()}")
    return record


def main():
    manifest, out = json.load(open(sys.argv[1])), sys.argv[2]
    os.makedirs(out, exist_ok=True)
    os.makedirs(FAULT, mode=0o700, exist_ok=True)
    checks = []
    with open(f"{out}/cases.jsonl", "w") as cases:
        only = os.environ.get("L07G3_ONLY")  # debugging: a subset, by a regex on the point or scenario
        for index, case in enumerate(manifest["cases"], 1):
            if only and not re.search(only, case.get("point") or case["scenario"]):
                continue
            started = time.time()
            before = len(checks)
            try:
                record = run_case(index, case, checks)
            except Exception as error:  # a broken case is a failed check, not a stopped run
                record = {"case": index, "error": repr(error)}
                checks.append({"case": f"{index:02d}", "label": "the case ran", "ok": False, "detail": repr(error)})
            record["seconds"] = round(time.time() - started, 1)
            cases.write(json.dumps(record) + "\n")
            cases.flush()
            failed = [c for c in checks[before:] if not c["ok"]]
            print(f"case {index:02d} {case.get('point') or case['scenario']}: "
                  f"{'ok' if not failed else 'FAILED ' + '; '.join(c['label'] for c in failed)}", flush=True)
    with open(f"{out}/checks.jsonl", "w") as handle:
        for item in checks:
            handle.write(json.dumps(item) + "\n")


if __name__ == "__main__":
    main()
