#!/usr/bin/env python3
"""S04A1 validator (see test-s04a1.sh and s04a1_driver.py).

  validate_s04a1.py EVIDENCE      check a run
  validate_s04a1.py --self-test   prove each fault fails a check

Every case: the crash was injected at its point; the keyed retry made no
second VM, run, execution or job; every live worker belongs to a live run with
its recorded PID and identity, and every live run has its worker; leases and
reservations are held exactly while their run is live; the case settled in
its allowed states with no TerminationUnknown; the store is intact; the
control VM was untouched. C14: an execution the crash kept from its worker
fails as start_failed, an exec never stops its VM, and a job's command runs
once, to exit 0."""
import copy
import glob
import json
import os
import sys

MANIFEST_CASES = 22
KNOWN_GAPS = []


def case_checks(record, baseline):
    """[(ok, label, detail)] for one case record."""
    out = []

    def check(ok, label, detail=""):
        out.append((bool(ok), label, detail))
    point, scenario = record.get("point"), record.get("scenario")
    store = record.get("store") or {}
    marker = record.get("marker") or {}

    # 1. Injected at its point, and the manager came back.
    check(record.get("crashed") and marker.get("point") == point, "the crash was injected at the point",
          f"crashed={record.get('crashed')} marker={marker}")
    check(record.get("managerAfterCrash") is None and record.get("relaunched") is True,
          "the manager was gone, and relaunched", f"{record.get('managerAfterCrash')} {record.get('relaunched')}")

    # 2. One of each for the key.
    replay = record.get("replay") or {}
    check(replay.get("status") in (200, 201, 202), "the keyed retry was answered", str(replay)[:300])
    first_op = (record.get("first") or {}).get("body", {}) if isinstance((record.get("first") or {}).get("body"), dict) else {}
    replay_op = replay.get("body") if isinstance(replay.get("body"), dict) else {}
    if first_op.get("operationId"):
        check(replay_op.get("operationId") == first_op["operationId"], "the retry returned the original operation",
              f"{first_op.get('operationId')} -> {replay_op.get('operationId')}")
    check(len(store.get("keys", [])) == 1, "exactly one operation for the key", str(store.get("keys")))
    runs_by_vm = {}
    for run in store.get("runs", []):
        if run.get("termination_confirmed_at") is None:
            runs_by_vm.setdefault(run["vm_id"], []).append(run["id"])
    check(all(len(ids) <= 1 for ids in runs_by_vm.values()), "at most one live run per VM", str(runs_by_vm))
    if scenario == "create":
        check(record.get("vmsNamed") in (0, 1), "never a second VM for the name", str(record.get("vmsNamed")))
    case_vm_ids = {v["id"] for v in store.get("vms", []) if v.get("name") != "s04a1-control"}
    if scenario == "exec":
        execs = [e for e in store.get("executions", []) if e.get("kind") == "exec" and e.get("vm_id") in case_vm_ids]
        check(len(execs) == 1, "exactly one execution", str(execs))
    if scenario in ("job", "cleanup"):
        check(len(store.get("jobs", [])) <= 1 and len(store.get("keys", [])) == 1, "exactly one job", str(store.get("jobs")))

    # 3. Processes against the store.
    live = {run["id"]: run for run in store.get("liveRuns", [])}
    workers = [p for p in record.get("processes", []) if p.get("kind") == "worker"]
    for worker in workers:
        run = live.get(worker.get("runId"))
        check(run is not None and run.get("owner_pid") == worker["pid"] and run.get("owner_start_identity") == worker.get("identity"),
              f"worker {worker['pid']} belongs to a live run with its PID and identity",
              f"{worker} vs {run}")
    for run_id in live:
        count = sum(1 for w in workers if w.get("runId") == run_id)
        check(count == 1, f"live run {run_id[:8]} has its worker", f"{count} workers")

    # 4. Leases and reservations follow their run.
    for kind in ("leases", "reservations"):
        bad = [row for row in store.get(kind, [])
               if (row.get("termination_confirmed_at") is None) != (row.get("released_at") is None)]
        check(not bad, f"{kind} are held exactly while their run is live", str(bad[:3]))

    # 5. Settled, and explained.
    states = {vm["id"]: vm for vm in store.get("vms", [])}
    case_vms = [v for v in states.values() if v.get("name", "").startswith("s04a1-") and v.get("name") != "s04a1-control"]
    case_runs = {r["id"] for r in store.get("runs", []) if r.get("vm_id") in {v["id"] for v in case_vms}}
    check(all(v.get("observed_state") != "TerminationUnknown" for v in states.values()),
          "no TerminationUnknown left", str([(v["name"], v["observed_state"]) for v in states.values()]))
    operation = record.get("operation") or {}
    if scenario == "create":
        # W07B1's designed recovery: an interrupted create fails explicitly,
        # and its VM, if one was recorded, is Failed (removable).
        succeeded = operation.get("state") == "succeeded" and record.get("vmsNamed") == 1
        interrupted = (operation.get("state") == "failed" and operation.get("errorCode") == "VM_CREATE_INTERRUPTED"
                       and all(v.get("observed_state") == "Failed" for v in case_vms))
        check(succeeded or interrupted, "the create succeeded, or failed explicitly as interrupted",
              f"{str(operation)[:200]} {[(v['name'], v['observed_state']) for v in case_vms]}")
    if scenario == "start":
        check(record.get("settled") and all(v.get("observed_state") in ("Running", "Stopped", "Failed") for v in case_vms),
              "the start settled (Running, or Stopped or Failed)", str(case_vms))
    if scenario == "stop":
        check(record.get("settled") and all(v.get("observed_state") == "Stopped" for v in case_vms), "the VM is Stopped",
              str(case_vms))
        check(not any(w.get("runId") in case_runs for w in workers), "the stopped VM has no worker", str(workers))
    if scenario == "exec":
        view = record.get("execution") or {}
        if point == "store.afterExecutionAcceptanceCommit":
            # C14: accepted, and the crash came before it was sent.
            check(view.get("state") == "failed" and view.get("reason") == "start_failed",
                  "the execution the crash kept from its worker failed as start_failed", str(view)[:200])
        else:
            check((view.get("state") == "completed" and view.get("exitCode") == 0)
                  or (view.get("state") == "failed" and view.get("reason") == "lost"),
                  "the execution finished (exit 0, or lost with that reason)", str(view)[:200])
        if view.get("reason") != "lost":
            check(not view.get("vmStoppedForEnforcement") and case_vms
                  and all(v.get("observed_state") == "Running" for v in case_vms),
                  "the VM kept running (never stopped for the execution)",
                  f"{view.get('vmStoppedForEnforcement')} {[(v['name'], v['observed_state']) for v in case_vms]}")
    if scenario in ("job", "cleanup"):
        primaries = [e for e in store.get("executions", []) if e.get("kind") == "primary" and e.get("vm_id") in case_vm_ids]
        check(len(primaries) == 1 and primaries[0].get("state") == "completed" and primaries[0].get("exit_code") == 0,
              "the job's command ran once, and exited 0", str(primaries))
        check(record.get("vmGone"), "the job's VM was removed by its cleanup", str(record.get("vmGone")))
        disks = [d for d in store.get("disks", []) if d.get("vm_id") in case_vm_ids]
        check(all(d.get("state") == "deleted" and not d.get("fileExists") for d in disks),
              "the job's writable disks are deleted, files and rows", str(disks))
        check(all(c.get("state") == "done" for c in store.get("cleanup", [])), "the cleanup intent is done",
              str(store.get("cleanup")))

    # 6. The store.
    check(store.get("integrity") == ["ok"] and not store.get("foreignKeys"), "the store is intact",
          f"{store.get('integrity')} {store.get('foreignKeys')}")

    # 7. The control VM.
    control = record.get("control") or {}
    base_workers = baseline.get("workers") or [{}]
    now_workers = control.get("workers") or []
    check(control.get("runId") == baseline.get("runId") and len(now_workers) == 1
          and now_workers[0].get("pid") == base_workers[0].get("pid")
          and now_workers[0].get("identity") == base_workers[0].get("identity"),
          "the control VM kept its run and worker", f"{control.get('runId')} {now_workers}")
    exec_view = control.get("exec") or {}
    check(exec_view.get("state") == "completed" and exec_view.get("exitCode") == 0, "the control VM runs commands",
          str(exec_view)[:200])

    # After the case's cleanup: none of its workers remain.
    left = [p for p in (record.get("afterCleanup") or {}).get("processes", [])
            if p.get("kind") == "worker" and p.get("runId") in case_runs]
    check(not left, "no worker of the case remains after its cleanup", str(left))
    return out


def validate(evidence):
    checks = []
    setup = json.load(open(os.path.join(evidence, "setup.json")))
    baseline = setup.get("baseline") or {}
    checks.append((open(os.path.join(evidence, "manager-has-fault-points.txt")).read().strip() == "1",
                   "the test manager was built with fault points", ""))
    checks.append((setup.get("controlRunning") and (baseline.get("exec") or {}).get("exitCode") == 0,
                   "setup: the control VM runs", str(baseline)[:200]))
    cases = sorted(glob.glob(os.path.join(evidence, "cases", "*.json")))
    for path in cases:
        record = json.load(open(path))
        results = case_checks(record, baseline)
        gap = record.get("knownGap")
        if gap:
            # A recorded gap task: its failures are reported, not counted, and
            # a gap that no longer reproduces fails, so that its task is closed.
            failing = [label for ok, label, _ in results if not ok]
            KNOWN_GAPS.append(f"{record['index']:02d} {record['point']} ({gap}): " + ("; ".join(failing) or "now passes"))
            checks.append((bool(failing), f"{record['index']:02d} {record['point']}: still reproduces {gap}",
                           "the case now passes: close the gap task and remove knownGap"))
            continue
        for ok, label, detail in results:
            checks.append((ok, f"{record['index']:02d} {record['point']}: {label}", detail))
    checks.append((len(cases) == MANIFEST_CASES, f"all {MANIFEST_CASES} manifest cases ran", f"{len(cases)} ran"))
    final = json.load(open(os.path.join(evidence, "final.json")))
    checks.append(((final.get("control") or {}).get("runId") == baseline.get("runId"),
                   "the control VM kept its run to the end", ""))
    checks.append((not [p for p in final.get("afterControlRemoved", []) if p.get("kind") == "worker"],
                   "no worker remains at the end", str(final.get("afterControlRemoved"))[:300]))
    leftover = open(os.path.join(evidence, "processes-after-cleanup.txt")).read().strip() \
        if os.path.exists(os.path.join(evidence, "processes-after-cleanup.txt")) else ""
    checks.append((leftover == "", "no process of the run remains after cleanup", leftover[:300]))
    return checks


def self_test():
    """A good case passes; each fault fails at least one check."""
    baseline = {"runId": "r-control", "workers": [{"pid": 10, "identity": "1:1", "runId": "r-control", "kind": "worker"}],
                "exec": {"state": "completed", "exitCode": 0}}
    good = {
        "index": 0, "point": "start.launched", "scenario": "start", "crashed": True,
        "marker": {"point": "start.launched"}, "managerAfterCrash": None, "relaunched": True,
        "first": {"status": 202, "body": {"operationId": "op1"}},
        "replay": {"status": 202, "body": {"operationId": "op1"}}, "settled": True,
        "operation": {"state": "succeeded"},
        "store": {"integrity": ["ok"], "foreignKeys": [], "keys": [{"scope": "s", "operation_id": "op1"}],
                  "liveRuns": [{"id": "r-control", "vm_id": "v-control", "owner_pid": 10, "owner_start_identity": "1:1"},
                               {"id": "r1", "vm_id": "v1", "owner_pid": 20, "owner_start_identity": "2:2"}],
                  "runs": [{"id": "r1", "vm_id": "v1", "termination_confirmed_at": None}],
                  "vms": [{"id": "v1", "name": "s04a1-00", "observed_state": "Running"},
                          {"id": "v-control", "name": "s04a1-control", "observed_state": "Running"}],
                  "leases": [{"run_id": "r1", "released_at": None, "termination_confirmed_at": None}],
                  "reservations": [{"run_id": "r1", "released_at": None, "termination_confirmed_at": None}],
                  "executions": [], "jobs": [], "cleanup": [], "disks": []},
        "processes": [{"pid": 10, "identity": "1:1", "runId": "r-control", "kind": "worker"},
                      {"pid": 20, "identity": "2:2", "runId": "r1", "kind": "worker"}],
        "control": {"runId": "r-control", "workers": [{"pid": 10, "identity": "1:1"}],
                    "exec": {"state": "completed", "exitCode": 0}},
        "afterCleanup": {"processes": [{"pid": 10, "identity": "1:1", "runId": "r-control", "kind": "worker"}]},
    }
    failures = []
    assert all(ok for ok, _, _ in case_checks(good, baseline)), [c for c in case_checks(good, baseline) if not c[0]]
    # C14's outcomes pass: an undelivered exec, and a job whose command ran.
    passing = {
        "undelivered exec": lambda r: (
            r.update(point="store.afterExecutionAcceptanceCommit", scenario="exec",
                     execution={"state": "failed", "reason": "start_failed", "vmStoppedForEnforcement": False}),
            r["marker"].update(point="store.afterExecutionAcceptanceCommit"),
            r["store"].update(executions=[{"kind": "exec", "vm_id": "v1"}])),
        "job": lambda r: (r.update(scenario="job", vmGone=True), r["store"].update(
            executions=[{"kind": "primary", "vm_id": "v1", "state": "completed", "exit_code": 0}])),
    }
    for name, change in passing.items():
        record = copy.deepcopy(good)
        change(record)
        assert all(ok for ok, _, _ in case_checks(record, baseline)), (name, [c for c in case_checks(record, baseline) if not c[0]])

    def mutate(name, change):
        record = copy.deepcopy(good)
        change(record)
        if all(ok for ok, _, _ in case_checks(record, baseline)):
            failures.append(name)
    mutate("duplicate live run", lambda r: (r["store"]["runs"].append({"id": "r2", "vm_id": "v1", "termination_confirmed_at": None}),
                                            r["store"]["liveRuns"].append({"id": "r2", "vm_id": "v1", "owner_pid": 30, "owner_start_identity": "3:3"}),
                                            r["processes"].append({"pid": 30, "identity": "3:3", "runId": "r2", "kind": "worker"})))
    mutate("second operation for the key", lambda r: r["store"]["keys"].append({"scope": "s", "operation_id": "op2"}))
    mutate("second execution", lambda r: (r.update(scenario="exec", execution={"state": "completed", "exitCode": 0}),
                                          r["store"].update(executions=[{"kind": "exec"}, {"kind": "exec"}])))
    mutate("worker identity mismatch", lambda r: r["processes"][1].update(identity="9:9"))
    mutate("unowned worker", lambda r: r["processes"].append({"pid": 40, "identity": "4:4", "runId": "r-gone", "kind": "worker"}))
    mutate("live run without worker", lambda r: r["processes"].pop(1))
    mutate("lease held after termination", lambda r: (r["store"]["leases"].append(
        {"run_id": "r0", "released_at": None, "termination_confirmed_at": "t"})))
    mutate("integrity not ok", lambda r: r["store"].update(integrity=["row 3 missing"]))
    mutate("missing marker", lambda r: r.update(marker=None))
    mutate("not crashed", lambda r: r.update(crashed=False))
    mutate("control worker replaced", lambda r: r["control"]["workers"][0].update(pid=11))
    mutate("TerminationUnknown left", lambda r: r["store"]["vms"][0].update(observed_state="TerminationUnknown"))
    mutate("retry answered with another operation", lambda r: r["replay"]["body"].update(operationId="op9"))
    primary = {"kind": "primary", "vm_id": "v1", "state": "completed", "exit_code": 0}
    mutate("job disk left", lambda r: (r.update(scenario="cleanup", vmGone=True),
                                       r["store"].update(executions=[dict(primary)],
                                                         disks=[{"vm_id": "v1", "state": "ready", "fileExists": True}])))
    mutate("job command never ran", lambda r: (r.update(scenario="job", vmGone=True), r["store"].update(
        executions=[dict(primary, state="failed", exit_code=None)])))
    undelivered = {"state": "failed", "reason": "start_failed", "vmStoppedForEnforcement": False}
    mutate("undelivered execution stopped its VM", lambda r: (
        r.update(point="store.afterExecutionAcceptanceCommit", scenario="exec",
                 execution={"state": "failed", "reason": "timed_out", "vmStoppedForEnforcement": True}),
        r["marker"].update(point="store.afterExecutionAcceptanceCommit"),
        r["store"].update(executions=[{"kind": "exec", "vm_id": "v1"}])))
    mutate("delivered execution failed as start_failed", lambda r: (
        r.update(point="exec.finished", scenario="exec", execution=dict(undelivered)),
        r["marker"].update(point="exec.finished"), r["store"].update(executions=[{"kind": "exec", "vm_id": "v1"}])))
    mutate("exec VM stopped", lambda r: (
        r.update(scenario="exec", execution={"state": "completed", "exitCode": 0, "vmStoppedForEnforcement": False}),
        r["store"].update(executions=[{"kind": "exec", "vm_id": "v1"}]), r["store"]["vms"][0].update(observed_state="Stopped")))
    mutate("case worker left after cleanup", lambda r: r["afterCleanup"]["processes"].append(
        {"pid": 20, "identity": "2:2", "runId": "r1", "kind": "worker"}))
    count = 19
    print(f"self-test: {count - len(failures)} of {count} faults fail a check" + (f"; NOT caught: {failures}" if failures else ""))
    print(f"RESULT: {'PASS' if not failures else 'FAIL'} (self-test)")
    return not failures


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(0 if self_test() else 1)
    results = validate(sys.argv[1])
    for ok, label, detail in results:
        print(f"{'PASS' if ok else 'FAIL'} {label}" + (f" -- {detail}" if detail and not ok else ""))
    for gap in KNOWN_GAPS:
        print(f"KNOWN-GAP {gap}")
    failed = [r for r in results if not r[0]]
    print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(results) - len(failed)}/{len(results)})")
    sys.exit(1 if failed else 0)
