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
once, to exit 0.

S04A2A (the evidence's manifest.json, from the run's manifest): a worker
point crashed its worker while the manager stayed up; an idle kill hit only
the PID whose start identity the store held; a case's `expect` (VM state,
failure code, execution) holds; no Virtualization process holds the disks of
a VM without a live run; and a recovered VM started again and ran a command.

S04A2B1: an extractor point crashed the extractor (the manager claims its
marker) while the manager stayed up; the image operation ended with its
expected code and reason; no staging or trash entry, blob without a row, or
extractor is left, and the failed image isn't listed; a crash expected to
leave files did; the image pulled again and a VM made from it read its file;
an orphaned extractor exited within 3 s of its parent, and not before; the
real `koala image pull --wait` exited 1 with one line naming the code and its
reason (wrapped within 100 columns), and waited through a manager restart.

S04A2B3a (`net` cases): the manager handed the point to the case VM's
koala-net, which crashed there (its own diagnostics line); a loss before
`ready` failed the start with NETWORK_UNAVAILABLE and left no run, worker,
Virtualization process or listener; a loss after it left the VM Degraded
(NETWORK_HELPER_LOST), its port free and its commands running; recovery (a
stop and start, or a manager restart) served the port again; no helper was
left a zombie or without its run; the control VM's port still served.

S04A2B3b (`broker` cases): the supervisor delivered the point to the broker,
which crashed there (its own log line); a granted VM's start still
succeeded; guest calls (the case VM's and the control VM's) worked again
within 20 s, also when a credential call restarted the broker first; a stopped
VM ended Stopped; no broker zombie, and at most one broker.

S04A2B2 (`cp-*` cases): the real `koala cp` never hung; a helper that died
was reported in one line (the code, what was not changed, what to do)
within 30 s, or, after publishing, the copy completed; the server's record
ended as expected; no helper process, staging tree (VM or host) or CLI
record was left; the destination is unchanged, absent or exact as
expected; a push copied exactly when run again; the manager stayed up."""
import copy
import glob
import json
import os
import sys

MANIFEST_CASES = 22  # S04A1's, for evidence from before manifest.json was kept
KNOWN_GAPS = []


def case_checks(record, baseline):
    """[(ok, label, detail)] for one case record."""
    out = []

    def check(ok, label, detail=""):
        out.append((bool(ok), label, detail))
    point, scenario = record.get("point"), record.get("scenario")
    store = record.get("store") or {}
    marker = record.get("marker") or {}
    worker_point = bool(point) and point.startswith("worker.")
    extractor_point = bool(point) and point.startswith("extractor.")
    image_case = scenario == "pull" or extractor_point
    expect = record.get("expect") or {}

    if scenario == "cli-pull":
        cli = record.get("cli") or {}
        check(record.get("crashed") and marker.get("point") == point, "the crash was injected at the point",
              f"crashed={record.get('crashed')} marker={marker}")
        if extractor_point:
            check(record.get("managerAfterCrash") is not None and record.get("managerAfterCrash") == record.get("managerBefore"),
                  "the manager stayed up", f"{record.get('managerBefore')} -> {record.get('managerAfterCrash')}")
        else:
            check(record.get("managerAfterCrash") is None and record.get("relaunched") is True,
                  "the manager was gone, and relaunched", f"{record.get('managerAfterCrash')} {record.get('relaunched')}")
            # Its wait outlived the crash: the outcome it printed exists only
            # after the relaunched manager's recovery. ("still waiting" shows
            # only if a poll lands while the manager is down: timing.)
            check(cli.get("exit") == 1 and expect.get("code") in (cli.get("stdout") or "")
                  and record.get("relaunched") is True,
                  "the CLI waited through the restart, for the relaunched manager's outcome",
                  f"exit={cli.get('exit')} stdout={cli.get('stdout')!r}")
        lines = (cli.get("stdout") or "").rstrip("\n").splitlines()
        # One line, whose reason may wrap: continuations start two spaces in.
        logical = " ".join(line.strip() for line in lines)
        wanted = f" {expect.get('code')}: {expect.get('reason')}"
        check(cli.get("exit") == 1 and lines and lines[0].startswith("failed ")
              and all(line.startswith("  ") for line in lines[1:]) and logical.endswith(wanted),
              f"koala printed one line: failed, {expect.get('code')} and the reason",
              f"exit={cli.get('exit')} stdout={cli.get('stdout')!r}")
        check(lines and all(len(line) <= 100 for line in lines), "its lines are within 100 columns",
              str([len(line) for line in lines]))
        tail(record, baseline, check)
        return out
    if scenario.startswith("cp-"):
        transfer_checks(record, expect, check)
        tail(record, baseline, check)
        return out
    if scenario == "net":
        net_checks(record, expect, check)
        tail(record, baseline, check)
        return out
    if scenario == "broker":
        broker_checks(record, check)
        tail(record, baseline, check)
        return out
    if scenario == "extractor-orphan":
        orphan = record.get("orphan") or {}
        check(orphan.get("pid") and orphan.get("aliveWithParent"), "the extractor waited while its parent lived",
              str(orphan))
        check(orphan.get("goneAfterParent") and orphan.get("seconds", 99) <= 3,
              "the orphaned extractor exited within 3 s of its parent", str(orphan))
        tail(record, baseline, check)
        return out

    # 1. Injected at its point (or killed by identity), and the manager came back.
    if scenario == "idle-kill":
        kill = record.get("kill") or {}
        check(record.get("crashed") and kill.get("killed") and kill.get("identity")
              and kill.get("liveIdentity") == kill.get("identity"),
              "the worker killed was the run's, by its start identity", str(kill))
    else:
        check(record.get("crashed") and marker.get("point") == point, "the crash was injected at the point",
              f"crashed={record.get('crashed')} marker={marker}")
    if worker_point:
        check(len(record.get("markerRuns") or []) == 1, "one worker crashed", str(record.get("markerRuns")))
    if extractor_point:
        check(marker.get("pid") and marker.get("pid") != record.get("managerBefore"),
              "the extractor crashed, not the manager", f"{marker} manager={record.get('managerBefore')}")
    if scenario == "manager-restart":
        check(record.get("managerRestarted") is True, "the manager restarted", str(record.get("managerRestarted")))
    elif worker_point or scenario == "idle-kill" or extractor_point:
        check(record.get("managerAfterCrash") is not None and record.get("managerAfterCrash") == record.get("managerBefore"),
              "the manager stayed up", f"{record.get('managerBefore')} -> {record.get('managerAfterCrash')}")
    else:
        check(record.get("managerAfterCrash") is None and record.get("relaunched") is True,
              "the manager was gone, and relaunched", f"{record.get('managerAfterCrash')} {record.get('relaunched')}")

    # 2. One of each for the key (a case that sent a request).
    replay = record.get("replay") or {}
    if record.get("key"):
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
    if scenario == "create" and extractor_point:
        check(record.get("vmsNamed") == 0, "the failed create left no VM", str(record.get("vmsNamed")))
    elif scenario == "create":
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
    if scenario == "exec" and not expect:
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

    # S04A2A: the expected outcome, Virtualization processes, and a usable VM.
    if expect.get("vm"):
        check(case_vms and all(v.get("observed_state") == expect["vm"] for v in case_vms),
              f"the VM ended {expect['vm']}", str([(v['name'], v['observed_state']) for v in case_vms]))
    if expect.get("code"):
        codes = [failure_code(view) for view in (record.get("vmViews") or {}).values()]
        check(codes and all(code == expect["code"] for code in codes), f"its failure is {expect['code']}", str(codes))
    if expect.get("execution"):
        view = record.get("execution") or {}
        wanted = expect["execution"]
        check(all(view.get(k) == v for k, v in wanted.items()),
              f"the execution ended {'/'.join(str(v) for v in wanted.values())}",
              str({k: view.get(k) for k in ("state", "reason", "exitCode")}))
    if "vz" in record:
        live_vms = {run.get("vm_id") for run in store.get("liveRuns", [])}
        held = [p for p in record.get("vz") or [] if not set(p.get("vmIds") or []) <= live_vms]
        check(not held, "no Virtualization process holds a VM without a live run", str(held))
        gone = {v["id"] for v in case_vms}
        after = [p for p in (record.get("afterCleanup") or {}).get("vz") or [] if set(p.get("vmIds") or []) & gone]
        check(not after, "no Virtualization process holds the case's disks after its cleanup", str(after))
    if "again" in record:
        again = record.get("again") or {}
        view = again.get("exec") or {}
        check(again.get("running") and view.get("state") == "completed" and view.get("exitCode") == 0,
              "the VM started again and ran a command", str(again)[:300])
    if image_case:
        image_checks(record, operation, expect, check)

    tail(record, baseline, check)

    # After the case's cleanup: none of its workers remain.
    left = [p for p in (record.get("afterCleanup") or {}).get("processes", [])
            if p.get("kind") == "worker" and p.get("runId") in case_runs]
    check(not left, "no worker of the case remains after its cleanup", str(left))
    return out


def image_checks(record, operation, expect, check):
    """S04A2B1: the image operation's outcome, the image store after recovery,
    and the image usable again."""
    wanted = expect.get("operation") or {}
    reason = (operation.get("result") or {}).get("reason") if isinstance(operation.get("result"), dict) else None
    check(wanted and all(operation.get(k) == v for k, v in wanted.items() if k != "reason")
          and (not wanted.get("reason") or reason == wanted["reason"]),
          f"the operation ended {wanted.get('state')} {wanted.get('errorCode')}"
          + (" with its reason" if wanted.get("reason") else ""),
          f"{ {k: operation.get(k) for k in ('state', 'errorCode')} } reason={reason!r}")
    image_store = record.get("imageStore") or {}
    check(image_store.get("contentStaging") == [] and image_store.get("preparedStaging") == ["channels"]
          and image_store.get("channels") == [] and image_store.get("trash") == [],
          "no staging or trash entry is left", str(image_store))
    check(image_store.get("unrecordedContent") == [] and image_store.get("unrecordedPrepared") == [],
          "every blob has its artifact row", str(image_store))
    check(record.get("extractorsAfter") == [], "no extractor is left running", str(record.get("extractorsAfter")))
    body = (record.get("request") or {}).get("body") or {}
    reference = body.get("reference") or (body.get("image") or {}).get("reference")
    check(reference and reference not in (record.get("imagesListed") or []), "the failed image isn't listed",
          f"{reference} in {record.get('imagesListed')}")
    if expect.get("leftovers"):
        at = record.get("imageStoreAtCrash") or {}
        left = (at.get("contentStaging") or [n for n in at.get("preparedStaging") or [] if n != "channels"]
                or at.get("channels") or at.get("trash") or at.get("unrecordedContent") or at.get("unrecordedPrepared"))
        check(left, "the crash left files for recovery to remove", str(at))
    again = record.get("againImage") or {}
    check((again.get("pull") or {}).get("state") == "succeeded" and again.get("listed"),
          "the image pulled again", str(again.get("pull"))[:200])
    view = again.get("exec") or {}
    check(again.get("running") and view.get("state") == "completed" and view.get("exitCode") == 0,
          "a VM made from it started and read its file", str(again)[:300])


def broker_checks(record, check):
    """S04A2B3b: one koala-broker case."""
    point, trigger = record.get("point"), record.get("trigger")
    marker = record.get("marker") or {}
    check(marker.get("point") == point and marker.get("pid"), "the supervisor delivered the point to the broker",
          str(marker))
    check(any(f"fault point {point}" in line for line in record.get("brokerLines") or []),
          "the broker crashed at the point (its own log says so)", str(record.get("brokerLines")))
    if trigger == "stop":
        check(record.get("state") == "Stopped", "the VM stopped", str(record.get("state")))
    else:
        check(record.get("started") and record.get("state") == "Running", "the granted VM was running",
              f"{record.get('started')} {record.get('state')}")
        recovered = record.get("recovered")
        check(recovered is not None and recovered <= 20, "its guest calls worked again within 20 s",
              f"{recovered} s")
    control_recovered = record.get("controlRecovered")
    check(control_recovered is not None and control_recovered <= 20,
          "the control VM's guest calls worked again within 20 s", f"{control_recovered} s")
    check(record.get("zombies") == [], "no broker was left a zombie", str(record.get("zombies")))
    check(len(record.get("brokers") or []) <= 1, "at most one broker runs", str(record.get("brokers")))
    check(record.get("managerAfterCrash") is not None and record.get("managerAfterCrash") == record.get("managerBefore"),
          "the manager stayed up", f"{record.get('managerBefore')} -> {record.get('managerAfterCrash')}")


def net_checks(record, expect, check):
    """S04A2B3a: one koala-net case."""
    point = record.get("point")
    marker = record.get("marker") or {}
    loss = record.get("afterLoss") or {}
    check(marker.get("point") == point and marker.get("pid"), "the manager handed the point to the helper",
          str(marker))
    check(any(f"fault point {point}" in line for line in record.get("helperLines") or []),
          "the helper crashed at the point (its own log says so)", str(record.get("helperLines")))
    if record.get("trigger") == "connect":
        check((record.get("before") or {}).get("running"), "the VM was running before the crash",
              str(record.get("before")))
    events = loss.get("events") or ""
    failed = loss.get("state") == "Failed"
    degraded = loss.get("state") == "Degraded" and "NETWORK_HELPER_LOST" in events
    outcome = expect.get("outcome")
    if outcome == "start-failed" or (outcome == "either" and failed):
        check(failed and failure_code(loss.get("view")) == "NETWORK_UNAVAILABLE",
              "the start failed with NETWORK_UNAVAILABLE",
              f"{loss.get('state')} {failure_code(loss.get('view'))}")
        check(not loss.get("liveRun") and not loss.get("workers") and not loss.get("vz"),
              "no run, worker or Virtualization process was left",
              f"{loss.get('liveRun')} {loss.get('workers')} {loss.get('vz')}")
    else:
        check(degraded, "the VM went Degraded with NETWORK_HELPER_LOST",
              f"{loss.get('state')} lost={'NETWORK_HELPER_LOST' in events}")
        execution = loss.get("exec") or {}
        check(execution.get("state") == "completed" and execution.get("exitCode") == 0,
              "the VM still ran a command", str(execution)[:200])
    check(loss.get("listening") is False, "its published port was released", str(loss.get("listening")))
    check(record.get("zombies") == [] and record.get("zombiesAfter") == [], "no helper was left a zombie",
          f"{record.get('zombies')} {record.get('zombiesAfter')}")
    recovered = record.get("recovered") or {}
    how = "the relaunched manager rebuilt it" if record.get("then") == "restart-manager" else "a stop and start"
    check(recovered.get("running") and recovered.get("serves"), f"its port served again ({how})", str(recovered))
    helpers = record.get("helpers") or {}
    check(helpers.get("count") == helpers.get("running"), "one helper per running VM, no more", str(helpers))
    check(record.get("controlServes") is True, "the control VM still served its port", str(record.get("controlServes")))
    if record.get("then") == "restart-manager":
        check(record.get("managerRestarted") is True, "the manager restarted", str(record.get("managerRestarted")))
    else:
        check(record.get("managerAfterCrash") is not None and record.get("managerAfterCrash") == record.get("managerBefore"),
              "the manager stayed up", f"{record.get('managerBefore')} -> {record.get('managerAfterCrash')}")


def transfer_checks(record, expect, check):
    """S04A2B2: one `koala cp` case."""
    cp = record.get("cp") or {}
    ledger = record.get("ledger") or {}
    push = record.get("scenario") in ("cp-push", "cp-kill-push")
    lines = (cp.get("stderr") or "").splitlines()
    check(record.get("setupRunning"), "the case's VM ran", str(record.get("setupRunning")))
    check(cp.get("transferId") and not cp.get("hung"), "koala cp started a transfer and never hung",
          f"hung={cp.get('hung')} seconds={cp.get('seconds')} transfer={cp.get('transferId')}")
    outcome = expect.get("cli")
    if outcome == "helper-failed":
        start = next((i for i, line in enumerate(lines) if line.startswith("koala: the copy failed")), None)
        logical = ""
        if start is not None:
            logical = lines[start] + "".join(" " + l.strip() for l in lines[start + 1:] if l.startswith("  "))
        unchanged = "nothing in the VM was changed" if push else "the host destination was not changed"
        check(cp.get("exit") == 1 and logical.startswith(
                  "koala: the copy failed: TRANSFER_HELPER_FAILED (host): the transfer helper stopped (signal 9); ")
              and unchanged in logical and logical.endswith("; run the command again"),
              "koala cp said the helper stopped, what didn't change, and what to do",
              f"exit={cp.get('exit')} {logical!r}")
        check((cp.get("seconds") or 999) <= 30, "it failed within 30 s", f"{cp.get('seconds')} s")
    elif outcome == "completed":
        check(cp.get("exit") == 0
              and "koala: the transfer helper stopped after publishing; the copy is complete" in lines,
              "koala cp completed, and said the helper stopped after publishing",
              f"exit={cp.get('exit')} stderr={cp.get('stderr')!r}")
    elif outcome == "killed":
        check(cp.get("killed"), "the CLI was killed after its first progress line", str(cp.get("killed")))
    check(all(len(line) <= 100 for line in lines), "its lines are within 100 columns",
          str([len(line) for line in lines if len(line) > 100]))
    wanted = expect.get("ledger") or {}
    check(wanted and all(ledger.get(k) == v for k, v in wanted.items()),
          f"the server's record ended {'/'.join(wanted.values())}",
          str({k: ledger.get(k) for k in ("state", "errorCode")}))
    check(record.get("helpersAfter") == [], "no helper process is left", str(record.get("helpersAfter")))
    if push:
        guest = record.get("guest") or {}
        check(guest and not guest.get("staging"), "no staging tree is left in the VM", str(guest))
        if expect.get("guest") == "absent":
            check(guest and not guest.get("exists"), "nothing was published in the VM", str(guest))
        if expect.get("again"):
            again = record.get("again") or {}
            check(again.get("exit") == 0 and record.get("againMatches"), "pushing again copied the tree exactly",
                  f"exit={again.get('exit')} matches={record.get('againMatches')}")
    else:
        host = record.get("host") or {}
        check(host.get("staging") == [], "no staging tree is left on the host", str(host.get("staging")))
        check(host.get("records") == [], "the CLI left no record for the transfer", str(host.get("records")))
        if expect.get("host") == "unchanged":
            check("tree" in host and host.get("tree") == record.get("before"), "the host destination is as it was",
                  f"{host.get('tree')} vs {record.get('before')}")
        elif expect.get("host") == "exact":
            check(record.get("hostMatches"), "the host destination holds the VM's tree exactly",
                  str(host.get("tree"))[:300])
    check(record.get("managerAfterCrash") is not None and record.get("managerAfterCrash") == record.get("managerBefore"),
          "the manager stayed up", f"{record.get('managerBefore')} -> {record.get('managerAfterCrash')}")
    # The run's CLI kept its records in the run, never in the user's own folder.
    check(record.get("userRecordsUnchanged") is True, "the user's own cli-transfers folder was not touched",
          str(record.get("userRecordsUnchanged")))
    if not push:
        check(record.get("isolatedRecords") is True, "the CLI kept its records in the run's own folder",
              str(record.get("isolatedRecords")))


def tail(record, baseline, check):
    """The store, and the control VM."""
    store = record.get("store") or {}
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


def failure_code(view):
    """The VM view's `lastFailure.code`, wherever the view nests it."""
    body = (view or {}).get("body") or {}
    for candidate in (body, body.get("vm") or {}):
        failure = candidate.get("lastFailure") if isinstance(candidate, dict) else None
        if isinstance(failure, dict):
            return failure.get("code")
    return None


def excuse(results, gap):
    """(the results that count, a line per excused check) for a known gap
    {"task": ..., "checks": [labels]}."""
    named = set(gap.get("checks") or [])
    counted, lines = [], []
    for ok, label, detail in results:
        if label in named:
            lines.append(f"({gap.get('task')}) {label}: " + ("reproduced" if not ok else "did not reproduce this run"))
        else:
            counted.append((ok, label, detail))
    return counted, lines


def validate(evidence):
    checks = []
    setup = json.load(open(os.path.join(evidence, "setup.json")))
    baseline = setup.get("baseline") or {}
    count = open(os.path.join(evidence, "manager-has-fault-points.txt")).read().strip()
    checks.append((count.isdigit() and int(count) >= 1, "the test manager was built with fault points", count))
    manifest_path = os.path.join(evidence, "manifest.json")
    manifest = json.load(open(manifest_path)) if os.path.exists(manifest_path) else {}
    if manifest.get("registry") == "fixture":  # S04A2B1
        path = os.path.join(evidence, "extractor-has-fault-points.txt")
        count = open(path).read().strip() if os.path.exists(path) else ""
        checks.append((count.isdigit() and int(count) >= 1, "the test extractor was built with fault points", count))
    checks.append((setup.get("controlRunning") and (baseline.get("exec") or {}).get("exitCode") == 0,
                   "setup: the control VM runs", str(baseline)[:200]))
    cases = sorted(glob.glob(os.path.join(evidence, "cases", "*.json")))
    for path in cases:
        record = json.load(open(path))
        results = case_checks(record, baseline)
        gap = record.get("knownGap")
        if isinstance(gap, dict):
            # S04A2A: a gap task that excuses named checks only; the others
            # count. Its checks may pass in some runs (a timing-dependent
            # defect), which is reported, not failed.
            label = record.get("point") or record.get("scenario")
            counted, lines = excuse(results, gap)
            KNOWN_GAPS.extend(f"{record['index']:02d} {label}: {line}" for line in lines)
            checks.extend((ok, f"{record['index']:02d} {label}: {name}", detail) for ok, name, detail in counted)
            continue
        if gap:
            # A recorded gap task: its failures are reported, not counted, and
            # a gap that no longer reproduces fails, so that its task is closed.
            failing = [label for ok, label, _ in results if not ok]
            KNOWN_GAPS.append(f"{record['index']:02d} {record['point']} ({gap}): " + ("; ".join(failing) or "now passes"))
            checks.append((bool(failing), f"{record['index']:02d} {record['point']}: still reproduces {gap}",
                           "the case now passes: close the gap task and remove knownGap"))
            continue
        for ok, label, detail in results:
            checks.append((ok, f"{record['index']:02d} {record.get('point') or record.get('scenario')}: {label}", detail))
    if any(c.get("scenario") == "broker" for c in manifest.get("cases", [])):  # S04A2B3b
        path = os.path.join(evidence, "broker-has-fault-points.txt")
        count = open(path).read().strip() if os.path.exists(path) else ""
        checks.append((count.isdigit() and int(count) >= 1, "the test koala-broker was built with fault points", count))
        checks.append(((setup.get("control") or {}).get("brokerCalls") is True,
                       "setup: the control VM's guest calls reach the upstream", str(setup.get("control"))[:200]))
    if any(c.get("scenario") == "net" for c in manifest.get("cases", [])):  # S04A2B3a
        path = os.path.join(evidence, "net-has-fault-points.txt")
        count = open(path).read().strip() if os.path.exists(path) else ""
        checks.append((count.isdigit() and int(count) >= 1, "the test koala-net was built with fault points", count))
    if any(c.get("scenario", "").startswith("cp-") for c in manifest.get("cases", [])):  # S04A2B2
        path = os.path.join(evidence, "transfer-helper-has-faults.txt")
        count = open(path).read().strip() if os.path.exists(path) else ""
        checks.append((count.isdigit() and int(count) >= 1, "the test transfer helper was built with faults", count))
    expected_cases = len(manifest["cases"]) if manifest else MANIFEST_CASES
    checks.append((len(cases) == expected_cases, f"all {expected_cases} manifest cases ran", f"{len(cases)} ran"))
    final_path = os.path.join(evidence, "final.json")
    final = json.load(open(final_path)) if os.path.exists(final_path) else {}
    checks.append((bool(final), "the run reached its end (final.json)", "no final.json: the driver stopped early"))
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
        "index": 0, "point": "start.launched", "scenario": "start", "crashed": True, "key": "k1",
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
    # S04A2A: a worker crashed after journaling a result; an idle worker killed.
    worker_good = copy.deepcopy(good)
    worker_good.update(
        point="worker.execution-result", scenario="exec", marker={"point": "worker.execution-result", "pid": 20},
        markerRuns=["r1"], managerBefore=5, managerAfterCrash=5, relaunched=None,
        expect={"vm": "Failed", "code": "WORKER_LOST",
                "execution": {"state": "completed", "reason": "exited", "exitCode": 0}},
        execution={"state": "completed", "reason": "exited", "exitCode": 0},
        vmViews={"v1": {"status": 200, "body": {"vm": {"lastFailure": {"code": "WORKER_LOST"}}}}},
        vz=[{"pid": 90, "files": 3, "vmIds": ["v-control"]}],
        again={"running": True, "exec": {"state": "completed", "exitCode": 0}})
    worker_good["store"].update(
        executions=[{"kind": "exec", "vm_id": "v1"}],
        liveRuns=[worker_good["store"]["liveRuns"][0]], runs=[{"id": "r1", "vm_id": "v1", "termination_confirmed_at": "t"}],
        leases=[{"run_id": "r1", "released_at": "t", "termination_confirmed_at": "t"}],
        reservations=[{"run_id": "r1", "released_at": "t", "termination_confirmed_at": "t"}])
    worker_good["store"]["vms"][0].update(observed_state="Failed")
    worker_good["processes"] = [worker_good["processes"][0]]
    worker_good["afterCleanup"]["vz"] = [{"pid": 90, "files": 3, "vmIds": ["v-control"]}]
    idle_good = copy.deepcopy(worker_good)
    idle_good.update(point=None, scenario="idle-kill", marker=None, markerRuns=None, execution=None,
                     kill={"runId": "r1", "pid": 20, "identity": "2:2", "liveIdentity": "2:2", "killed": True},
                     expect={"vm": "Failed", "code": "WORKER_LOST"})
    idle_good.pop("key")
    for name, sample in (("worker crash", worker_good), ("idle kill", idle_good)):
        assert all(ok for ok, _, _ in case_checks(sample, baseline)), (name, [c for c in case_checks(sample, baseline) if not c[0]])

    def mutate_from(sample, name, change):
        record = copy.deepcopy(sample)
        change(record)
        if all(ok for ok, _, _ in case_checks(record, baseline)):
            failures.append(name)
    mutate_from(worker_good, "worker point: the manager restarted", lambda r: r.update(managerAfterCrash=6))
    mutate_from(worker_good, "worker point: two workers crashed", lambda r: r.update(markerRuns=["r1", "r9"]))
    mutate_from(worker_good, "VM not in its expected state", lambda r: r["store"]["vms"][0].update(observed_state="Stopped"))
    mutate_from(worker_good, "another failure code", lambda r: r["vmViews"]["v1"]["body"]["vm"]["lastFailure"].update(
        code="WORKER_CONTROL_UNKNOWN"))
    mutate_from(worker_good, "journaled result marked lost", lambda r: r.update(
        execution={"state": "failed", "reason": "lost", "exitCode": None}))
    mutate_from(worker_good, "Virtualization process holds a dead VM", lambda r: r["vz"].append(
        {"pid": 91, "files": 2, "vmIds": ["v1"]}))
    mutate_from(worker_good, "Virtualization process left after cleanup", lambda r: r["afterCleanup"]["vz"].append(
        {"pid": 91, "files": 2, "vmIds": ["v1"]}))
    mutate_from(worker_good, "the VM didn't start again", lambda r: r["again"].update(running=False))
    mutate_from(idle_good, "killed a PID with another identity", lambda r: r["kill"].update(liveIdentity="9:9"))
    # A per-check known gap excuses only its own check.
    gap = {"task": "C15", "checks": ["the VM started again and ran a command"]}
    broken_again = copy.deepcopy(worker_good)
    broken_again["again"].update(running=False)
    counted, lines = excuse(case_checks(broken_again, baseline), gap)
    assert all(ok for ok, _, _ in counted) and lines and "reproduced" in lines[0], lines
    broken_more = copy.deepcopy(broken_again)
    broken_more["store"]["vms"][0].update(observed_state="Stopped")
    if all(ok for ok, _, _ in excuse(case_checks(broken_more, baseline), gap)[0]):
        failures.append("a known gap excused another check")
    # S04A2B1: an extractor crashed during a pull; the manager during a pull;
    # an orphaned extractor.
    clean = {"contentStaging": [], "preparedStaging": ["channels"], "channels": [], "trash": [],
             "unrecordedContent": [], "unrecordedPrepared": []}
    reference = "127.0.0.1:1/unique/0:v1"
    helper_reason = "the image helper failed (exit status 86); run the command again"
    pull_good = copy.deepcopy(good)
    pull_good.update(
        point="extractor.unpacked", scenario="pull", marker={"point": "extractor.unpacked", "pid": 77},
        managerBefore=5, managerAfterCrash=5, relaunched=None,
        request={"method": "POST", "path": "/v1/images/pull", "body": {"reference": reference}},
        expect={"operation": {"state": "failed", "errorCode": "IMAGE_PREPARATION_FAILED", "reason": helper_reason}},
        operation={"state": "failed", "errorCode": "IMAGE_PREPARATION_FAILED", "result": {"reason": helper_reason}},
        imageStore=dict(clean), imageStoreAtCrash=dict(clean), extractorsAfter=[], imagesListed=["127.0.0.1:1/tools/busybox:v1"],
        againImage={"pull": {"state": "succeeded"}, "listed": True, "running": True,
                    "exec": {"state": "completed", "exitCode": 0}})
    pull_good["store"].update(liveRuns=[pull_good["store"]["liveRuns"][0]], runs=[], leases=[], reservations=[],
                              vms=[pull_good["store"]["vms"][1]])
    pull_good["processes"] = [pull_good["processes"][0]]
    interrupted_reason = "the manager restarted during the pull; run the command again"
    manager_pull = copy.deepcopy(pull_good)
    manager_pull.update(
        point="image.prepared-linked", marker={"point": "image.prepared-linked", "pid": 5},
        managerAfterCrash=None, relaunched=True,
        expect={"operation": {"state": "failed", "errorCode": "IMAGE_PULL_INTERRUPTED", "reason": interrupted_reason},
                "leftovers": True},
        operation={"state": "failed", "errorCode": "IMAGE_PULL_INTERRUPTED", "result": {"reason": interrupted_reason}},
        imageStoreAtCrash=dict(clean, preparedStaging=["channels", "ext4-1"], unrecordedPrepared=["ab"]))
    orphan_good = {"index": 11, "point": None, "scenario": "extractor-orphan",
                   "orphan": {"pid": 88, "aliveWithParent": True, "goneAfterParent": True, "seconds": 0.2},
                   "store": copy.deepcopy(pull_good["store"]), "control": copy.deepcopy(good["control"])}
    for name, sample in (("extractor crash", pull_good), ("manager crash in a pull", manager_pull),
                         ("orphan", orphan_good)):
        assert all(ok for ok, _, _ in case_checks(sample, baseline)), (name, [c for c in case_checks(sample, baseline) if not c[0]])
    mutate_from(pull_good, "extractor point: the manager restarted", lambda r: r.update(managerAfterCrash=6))
    mutate_from(pull_good, "extractor point: the manager's own PID in the marker", lambda r: r["marker"].update(pid=5))
    mutate_from(pull_good, "a crash reported as IMAGE_INCOMPATIBLE", lambda r: r["operation"].update(
        errorCode="IMAGE_INCOMPATIBLE"))
    mutate_from(pull_good, "no reason", lambda r: r["operation"].pop("result"))
    mutate_from(manager_pull, "an interrupted pull left pending", lambda r: r.update(
        operation={"state": "pending", "errorCode": None}))
    mutate_from(pull_good, "staging left", lambda r: r["imageStore"].update(preparedStaging=["channels", "ext4-1"]))
    mutate_from(pull_good, "trash left", lambda r: r["imageStore"].update(trash=["1"]))
    mutate_from(pull_good, "a blob without a row", lambda r: r["imageStore"].update(unrecordedContent=["cd"]))
    mutate_from(pull_good, "an extractor left running", lambda r: r.update(extractorsAfter=[{"pid": 77}]))
    mutate_from(pull_good, "the failed image listed", lambda r: r["imagesListed"].append(reference))
    mutate_from(pull_good, "the image didn't pull again", lambda r: r["againImage"]["pull"].update(state="failed"))
    mutate_from(pull_good, "its VM didn't read the file", lambda r: r["againImage"]["exec"].update(exitCode=1))
    mutate_from(manager_pull, "no leftovers where the crash should leave some",
                lambda r: r.update(imageStoreAtCrash=dict(clean)))
    mutate_from(orphan_good, "the orphan stayed", lambda r: r["orphan"].update(goneAfterParent=False))
    mutate_from(orphan_good, "the orphan was slow", lambda r: r["orphan"].update(seconds=4.5))
    mutate_from(orphan_good, "the extractor never waited", lambda r: r["orphan"].update(aliveWithParent=False))
    cli_good = {"index": 12, "point": "image.prepared-linked", "scenario": "cli-pull", "crashed": True,
                "marker": {"point": "image.prepared-linked", "pid": 5}, "managerBefore": 5,
                "managerAfterCrash": None, "relaunched": True,
                "expect": {"code": "IMAGE_PULL_INTERRUPTED", "reason": interrupted_reason},
                "cli": {"exit": 1, "stdout": f"failed op1 IMAGE_PULL_INTERRUPTED: {interrupted_reason}\n",
                        "stderr": "accepted operation op1\nkoala: manager unreachable; still waiting for op1\n"},
                "store": copy.deepcopy(pull_good["store"]), "control": copy.deepcopy(good["control"])}
    assert all(ok for ok, _, _ in case_checks(cli_good, baseline)), [c for c in case_checks(cli_good, baseline) if not c[0]]
    mutate_from(cli_good, "koala printed another code", lambda r: r["cli"].update(
        stdout="failed op1 IMAGE_INCOMPATIBLE\n"))
    mutate_from(cli_good, "koala printed no reason", lambda r: r["cli"].update(
        stdout="failed op1 IMAGE_PULL_INTERRUPTED\n"))
    mutate_from(cli_good, "koala gave up waiting", lambda r: r["cli"].update(exit=3, stdout=""))
    mutate_from(cli_good, "koala ended at the restart", lambda r: r["cli"].update(
        exit=1, stdout="", stderr="koala: the manager closed the connection\n"))
    mutate_from(cli_good, "a line past 100 columns", lambda r: r["cli"].update(
        stdout=f"failed {'0' * 40} IMAGE_PULL_INTERRUPTED: {interrupted_reason}\n"))
    wrapped = copy.deepcopy(cli_good)
    wrapped["cli"]["stdout"] = ("failed 6c376bcc-e41d-4753-9066-ee42f32f3826 IMAGE_PULL_INTERRUPTED: the manager "
                                "restarted during the\n  pull; run the command again\n")
    assert all(ok for ok, _, _ in case_checks(wrapped, baseline)), [c for c in case_checks(wrapped, baseline) if not c[0]]
    # S04A2B2: koala cp cases.
    store_ok = copy.deepcopy(pull_good["store"])
    push_reason = ("koala: the copy failed: TRANSFER_HELPER_FAILED (host): the transfer helper stopped (signal 9);\n"
                   "  nothing in the VM was changed; run the command again\n")
    push_good = {"index": 14, "point": "send-hashed", "scenario": "cp-push", "setupRunning": True,
                 "managerBefore": 5, "managerAfterCrash": 5,
                 "expect": {"cli": "helper-failed", "ledger": {"state": "cancelled", "errorCode": "TRANSFER_CANCELLED"},
                            "guest": "absent", "again": True},
                 "cp": {"exit": 1, "seconds": 3.1, "hung": False, "transferId": "t1",
                        "stderr": "transfer t1\n" + push_reason},
                 "ledger": {"state": "cancelled", "errorCode": "TRANSFER_CANCELLED"}, "helpersAfter": [],
                 "guest": {"exists": False, "staging": False}, "again": {"exit": 0}, "againMatches": True,
                 "userRecordsUnchanged": True,
                 "store": store_ok, "control": copy.deepcopy(good["control"])}
    tree = {"a": "file:1", "sub": "dir", "sub/b": "file:2"}
    pull_done = {"index": 15, "point": "after-publish", "scenario": "cp-pull", "setupRunning": True,
                 "managerBefore": 5, "managerAfterCrash": 5,
                 "expect": {"cli": "completed", "ledger": {"state": "completed"}, "host": "exact"},
                 "cp": {"exit": 0, "seconds": 2.0, "hung": False, "transferId": "t2", "stderr":
                        "transfer t2\nkoala: the transfer helper stopped after publishing; the copy is complete\n"},
                 "ledger": {"state": "completed"}, "helpersAfter": [], "before": None,
                 "host": {"tree": tree, "staging": [], "records": []}, "hostMatches": True,
                 "userRecordsUnchanged": True, "isolatedRecords": True,
                 "store": store_ok, "control": copy.deepcopy(good["control"])}
    pull_kept = copy.deepcopy(pull_done)
    pull_kept.update(point="after-prepare", expect={"cli": "helper-failed", "host": "unchanged",
                                                    "ledger": {"state": "cancelled", "errorCode": "TRANSFER_CANCELLED"}},
                     cp={"exit": 1, "seconds": 2.0, "hung": False, "transferId": "t3", "stderr":
                         "transfer t3\nkoala: the copy failed: TRANSFER_HELPER_FAILED (host): the transfer helper "
                         "stopped (signal 9);\n  the host destination was not changed; run the command again\n"},
                     ledger={"state": "cancelled", "errorCode": "TRANSFER_CANCELLED"},
                     host={"tree": None, "staging": [], "records": []}, hostMatches=False)
    for name, sample in (("push helper died", push_good), ("pull completed by recovery", pull_done),
                         ("pull helper died", pull_kept)):
        assert all(ok for ok, _, _ in case_checks(sample, baseline)), (name, [c for c in case_checks(sample, baseline) if not c[0]])
    mutate_from(push_good, "koala cp hung", lambda r: r["cp"].update(hung=True, exit=-9))
    mutate_from(push_good, "koala cp reported the old code", lambda r: r["cp"].update(
        stderr="transfer t1\nkoala: the copy failed: TRANSFER_CANCELLED\n"))
    mutate_from(push_good, "koala cp took minutes to fail", lambda r: r["cp"].update(seconds=95))
    mutate_from(push_good, "staging left in the VM", lambda r: r["guest"].update(staging=True))
    mutate_from(push_good, "published in the VM", lambda r: r["guest"].update(exists=True))
    mutate_from(push_good, "pushing again failed", lambda r: r.update(againMatches=False))
    mutate_from(push_good, "a helper left running", lambda r: r.update(helpersAfter=["123 koala-transfer send"]))
    mutate_from(pull_done, "a published copy reported as failed", lambda r: r["cp"].update(exit=1))
    mutate_from(pull_done, "the server's record cancelled", lambda r: r.update(
        ledger={"state": "cancelled", "errorCode": "TRANSFER_CANCELLED"}))
    mutate_from(pull_done, "the destination is wrong", lambda r: r.update(hostMatches=False))
    mutate_from(pull_kept, "host staging left", lambda r: r["host"].update(staging=[".koala-transfer-t3"]))
    mutate_from(pull_kept, "a CLI record left", lambda r: r["host"].update(records=["t3.prepared"]))
    mutate_from(pull_kept, "the destination changed", lambda r: r["host"].update(tree={"a": "file:9"}))
    mutate_from(pull_kept, "a line past 100 columns", lambda r: r["cp"].update(stderr="x" * 101 + "\n"))
    mutate_from(push_good, "the user's own records touched", lambda r: r.update(userRecordsUnchanged=False))
    mutate_from(pull_done, "the CLI used another records folder", lambda r: r.update(isolatedRecords=False))
    # S04A2B3a: koala-net cases.
    net_failed = {"index": 0, "point": "net.listeners-bound", "scenario": "net", "trigger": "start",
                  "expect": {"outcome": "start-failed"}, "marker": {"point": "net.listeners-bound", "pid": 9},
                  "helperLines": ["koala-net: fault point net.listeners-bound"],
                  "afterLoss": {"state": "Failed", "listening": False, "events": "",
                                "view": {"status": 200, "body": {"vm": {"lastFailure": {"code": "NETWORK_UNAVAILABLE"}}}},
                                "liveRun": None, "workers": [], "vz": []},
                  "zombies": [], "zombiesAfter": [], "recovered": {"running": True, "serves": True},
                  "helpers": {"running": 2, "count": 2}, "controlServes": True,
                  "managerBefore": 5, "managerAfterCrash": 5,
                  "store": copy.deepcopy(pull_good["store"]), "control": copy.deepcopy(good["control"])}
    net_lost = copy.deepcopy(net_failed)
    net_lost.update(point="net.published-accepted", trigger="connect", expect={"outcome": "degraded"},
                    marker={"point": "net.published-accepted", "pid": 9},
                    helperLines=["koala-net: fault point net.published-accepted"], before={"running": True})
    net_lost["afterLoss"].update(state="Degraded", events="vm.degraded error=NETWORK_HELPER_LOST",
                                 exec={"state": "completed", "exitCode": 0})
    for name, sample in (("net start failed", net_failed), ("net lost", net_lost)):
        assert all(ok for ok, _, _ in case_checks(sample, baseline)), (name, [c for c in case_checks(sample, baseline) if not c[0]])
    mutate_from(net_failed, "the helper never crashed", lambda r: r.update(helperLines=[]))
    mutate_from(net_failed, "another failure code", lambda r: r["afterLoss"]["view"]["body"]["vm"]["lastFailure"].update(
        code="WORKER_LOST"))
    mutate_from(net_failed, "a worker left after a failed start", lambda r: r["afterLoss"].update(workers=[{"pid": 3}]))
    mutate_from(net_failed, "the port still bound", lambda r: r["afterLoss"].update(listening=True))
    mutate_from(net_failed, "a zombie helper", lambda r: r.update(zombies=["77 1 Z koala-net"]))
    mutate_from(net_failed, "the port never served again", lambda r: r["recovered"].update(serves=False))
    mutate_from(net_failed, "a stray helper", lambda r: r["helpers"].update(count=3))
    mutate_from(net_failed, "the control VM stopped serving", lambda r: r.update(controlServes=False))
    mutate_from(net_lost, "not Degraded after the loss", lambda r: r["afterLoss"].update(state="Running"))
    mutate_from(net_lost, "no NETWORK_HELPER_LOST event", lambda r: r["afterLoss"].update(events=""))
    mutate_from(net_lost, "the VM stopped running commands", lambda r: r["afterLoss"]["exec"].update(exitCode=None))
    # S04A2B3b: koala-broker cases.
    broker_good = {"index": 0, "point": "broker.request", "scenario": "broker", "trigger": "call-then-credential",
                   "marker": {"point": "broker.request", "pid": 44},
                   "brokerLines": ["koala-broker: fault point broker.request"], "started": True, "state": "Running",
                   "recovered": 2.5, "controlRecovered": 0.4, "zombies": [], "brokers": [45],
                   "managerBefore": 5, "managerAfterCrash": 5,
                   "store": copy.deepcopy(pull_good["store"]), "control": copy.deepcopy(good["control"])}
    broker_stop = copy.deepcopy(broker_good)
    broker_stop.update(point="broker.detach", trigger="stop", state="Stopped", recovered=None,
                       marker={"point": "broker.detach", "pid": 44},
                       brokerLines=["koala-broker: fault point broker.detach"])
    for name, sample in (("broker request", broker_good), ("broker detach", broker_stop)):
        assert all(ok for ok, _, _ in case_checks(sample, baseline)), (name, [c for c in case_checks(sample, baseline) if not c[0]])
    mutate_from(broker_good, "the point never reached the broker", lambda r: r.update(marker=None))
    mutate_from(broker_good, "the broker never crashed", lambda r: r.update(brokerLines=[]))
    mutate_from(broker_good, "calls never came back (runs not re-attached)", lambda r: r.update(recovered=None))
    mutate_from(broker_good, "calls came back too slowly", lambda r: r.update(recovered=45))
    mutate_from(broker_good, "the control VM's calls never came back", lambda r: r.update(controlRecovered=None))
    mutate_from(broker_good, "a zombie broker", lambda r: r.update(zombies=["44 5 Z koala-broker"]))
    mutate_from(broker_good, "two brokers", lambda r: r.update(brokers=[45, 46]))
    mutate_from(broker_good, "the start failed", lambda r: r.update(trigger="start", started=False, state="Failed"))
    mutate_from(broker_stop, "the VM didn't stop", lambda r: r.update(state="Running"))
    count = 86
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
