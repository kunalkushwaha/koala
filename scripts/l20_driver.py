#!/usr/bin/env python3
"""L20: one tick of the weeks-long run (docs/tasks/L20.md), as the user in
longrun-l20, from a systemd user timer every 5 minutes. Records every
operation to OUT/ops.jsonl (time, kind, target, ok, seconds, detail); never
repairs anything but a VM that should run and doesn't.

  l20_driver.py tick OUT
"""
import json
import os
import subprocess
import sys
import time
import urllib.request

OUT = sys.argv[2]
STATE = os.path.join(OUT, "driver-state.json")
IMAGE = "docker.io/library/alpine:3"
HOUR, DAY = 3600, 86400
# The VMs that stay, and how each is created.
STAYING = {
    "dev": ["--image", IMAGE],
    # alpine's busybox has no httpd; the busybox image's has.
    "web": ["--image", "docker.io/library/busybox:1", "--mode", "service", "--publish", "127.0.0.1:18080:8080",
            "--", "httpd", "-f", "-p", "8080", "-h", "/etc"],
    "granted": ["--image", IMAGE, "--no-internet", "--domain", "pypi.org"],
}


def op(kind, target, ok, seconds, detail=""):
    record = {"time": time.time(), "kind": kind, "target": target, "ok": ok,
              "seconds": round(seconds, 3), "detail": detail[-400:]}
    with open(os.path.join(OUT, "ops.jsonl"), "a") as handle:
        handle.write(json.dumps(record, sort_keys=True) + "\n")
    return ok


def koala(*args, timeout=600):
    started = time.time()
    try:
        done = subprocess.run(["koala", *args], capture_output=True, text=True, timeout=timeout)
        return done.returncode, (done.stdout + done.stderr).strip(), time.time() - started
    except subprocess.TimeoutExpired:
        return 124, f"timed out after {timeout} s", time.time() - started


def timed(kind, target, *args, timeout=600, expect=None):
    code, output, seconds = koala(*args, timeout=timeout)
    ok = code == 0 and (expect is None or expect in output)
    return op(kind, target, ok, seconds, f"exit {code}: {output}")


def states():
    code, output, _ = koala("list", "--json", timeout=120)
    if code != 0:
        op("list", "-", False, 0, output)
        return None
    return {vm["name"]: vm.get("observedState", "") for vm in json.loads(output)["items"]}


def ensure():
    found = states()
    if found is None:
        # Koala doesn't start at boot (by design for now): after a restart the
        # user starts the manager, and so does this.
        timed("manager-start", "-", "system", "start")
        found = states()
        if found is None:
            return
    for name, spec in STAYING.items():
        if name not in found:
            timed("create", name, "create", name, "--wait", *spec)  # --wait before the spec: after "--" it is the command's
            timed("start", name, "start", name, "--wait")
        elif found[name] != "Running":
            timed("restart", name, "start", name, "--wait", expect=None)
            op("restart-found", name, True, 0, json.dumps(found, sort_keys=True))


def http_probe():
    started = time.time()
    try:
        with urllib.request.urlopen("http://127.0.0.1:18080/hostname", timeout=10) as response:
            body = response.read().decode(errors="replace")
            op("http", "web", response.status == 200, time.time() - started, body.strip())
    except Exception as error:
        op("http", "web", False, time.time() - started, repr(error))


def grant_check():
    script = ("wget -q -T 15 -O /dev/null https://pypi.org/simple/ && echo granted-ok || echo granted-FAIL; "
              "wget -q -T 8 -O /dev/null https://example.com && echo other-LEAK || echo other-refused")
    code, output, seconds = koala("exec", "granted", "--", "sh", "-c", script, timeout=120)
    op("grant", "granted", code == 0 and "granted-ok" in output and "other-refused" in output,
       seconds, f"exit {code}: {output}")


def churn():
    timed("churn.create", "churn", "create", "churn", "--image", IMAGE, "--wait")
    timed("churn.start", "churn", "start", "churn", "--wait")
    timed("churn.exec", "churn", "exec", "churn", "--", "true", timeout=120)
    timed("churn.stop", "churn", "stop", "churn", "--wait")
    timed("churn.rm", "churn", "rm", "churn", "--wait")


def daily_restart():
    timed("cycle.stop", "dev", "stop", "dev", "--wait")
    timed("cycle.start", "dev", "start", "dev", "--wait")


# Each periodic step, its period, and what it does.
PERIODIC = [
    ("job", 30 * 60, lambda: timed("job", "-", "run", "--image", IMAGE, "--", "sh", "-c", "echo job-ok",
                                   expect="job-ok")),
    ("hourly", HOUR, lambda: (grant_check(),
                              timed("kernel", "dev", "exec", "dev", "--", "uname", "-r", timeout=120))),
    ("daily", DAY, lambda: (churn(), daily_restart())),
]


def main():
    if sys.argv[1] != "tick":
        sys.exit("usage: l20_driver.py tick OUT")
    try:
        last = json.load(open(STATE))
    except (OSError, ValueError):
        last = {}
    began = time.time()
    ensure()
    timed("exec", "dev", "exec", "dev", "--", "true", timeout=120)
    http_probe()
    now = time.time()
    for name, period, step in PERIODIC:
        if now - last.get(name, 0) >= period:
            last[name] = now
            with open(STATE, "w") as handle:
                json.dump(last, handle)
            step()
    op("tick", "-", True, time.time() - began)


if __name__ == "__main__":
    main()
