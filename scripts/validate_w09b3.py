#!/usr/bin/env python3
"""Independent checks over W09B3 evidence: the full systemd/Docker
environment journey on the production manager."""
import json
import math
import re
import sqlite3
import sys
from datetime import datetime
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    cases = evidence / "cases"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W09B3 validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name):
        return text(f"{name}.exit").strip()

    def js(name):
        return json.loads(text(name) or "null")

    # AC1: a full environment with systemd, Docker and containerd.
    require(code("create") == "0" and code("start") == "0", f"create and start: {text('create.err')} {text('start.err')}")
    vm = js("inspect.out")
    require(vm["spec"]["profile"] == "full" and vm["observedState"] == "Running", f"a running full VM: {vm['observedState']}")
    state = text("systemd.out").splitlines()[0] if text("systemd.out") else ""
    require(state in ("running", "degraded"), f"systemd reports running or degraded: {text('systemd.out')}")
    require(code("units") == "0" and text("units.out").split() == ["active", "active"], f"docker and containerd active: {text('units.out')}")

    # AC2: Docker without internet.
    require(code("cp-rootfs") == "0" and code("docker-import") == "0" and "sha256:" in text("docker-import.out"),
            f"the copied tar was imported: {text('docker-import.err')}")
    require(code("docker-run") == "0" and text("docker-run.out") == "docker-ok\n", f"docker run --network none: {text('docker-run.out')} {text('docker-run.err')}")
    require(code("docker-detached") == "0" and text("docker-ps.out").startswith("ticker Up"), f"a detached container runs: {text('docker-ps.out')}")

    # AC3: everyday use.
    require(code("exec-write") == "0" and text("exec-write.out") == "dev-42\nsrc-v1\n", "the volume takes writes and the RO share is readable")
    require(code("exec-ro") == "0" and text("exec-ro.out") == "refused\n", "a write to the RO share fails")
    require(code("cp-in") == "0" and code("cp-back") == "0" and text("tree-same").strip() == "same", f"cp in and back: {text('tree-diff.txt')}")
    require(code("logs-exec") == "0" and "dev-42" in text("logs-exec.out"), "logs shows an exec's output")
    stats = js("stats.out")
    require(code("stats") == "0" and stats["host"]["guestMemoryBytes"] == 1024 << 20, f"stats of the full VM: {stats.get('host')}")
    require(code("console") == "0" and len(text("console.out")) > 200, "console shows the serial ring")

    # AC4: across a manager SIGKILL.
    require("detached" in text("long.err"), f"SIGTERM detached the long exec: {text('long.err')}")
    after = js("inspect-after.out")
    require(after["observedState"] in ("Degraded", "Running"), f"the VM survives the manager loss: {after['observedState']}")
    require(code("long-attach") == "5" and "long-done" in text("long-attach.out"), f"attach after the restart: {code('long-attach')}")
    require(text("docker-ps-after.out").startswith("ticker Up"), f"the container kept running: {text('docker-ps-after.out')} {text('docker-ps-after.err')}")
    require(code("exec-after") == "0" and text("exec-after.out") == "dev-42\n" and text("cp-after.host") == "dev-42\n"
            and code("logs-after") == "0" and code("stats-after") == "0", "exec, cp, logs and stats after the restart")

    # AC5: cleanup and measurements.
    require(code("stop") == "0" and code("rm") == "0" and code("volume-rm") == "0", "stop, rm and volume rm")
    require(js("list-final.out")["items"] == [] and js("volumes-final.out")["items"] == [], "nothing remains")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    # AC6: boot and lifecycle measurements (observations against F11).
    boot = evidence / "boot"
    cycles = int((evidence / "cycles.txt").read_text().strip())

    def seconds(path):
        try:
            return float(path.read_text().strip())
        except (OSError, ValueError):
            return None

    def series(names):
        values = [seconds(path) for path in names]
        require(all(v is not None for v in values), f"every sample recorded: {[str(p) for p in names]}")
        return values

    def summary(values):
        ordered = sorted(values)
        rank = max(1, math.ceil(0.95 * len(ordered)))  # nearest-rank p95
        middle = len(ordered) // 2
        median = ordered[middle] if len(ordered) % 2 else (ordered[middle - 1] + ordered[middle]) / 2
        return {"samples": values, "n": len(values), "min": ordered[0], "median": round(median, 3),
                "max": ordered[-1], "p95": ordered[rank - 1]}

    full = range(1, cycles + 1)
    measures = {
        "full.cold.start": series([cases / "start.seconds"]),
        "full.cold.firstExec": series([boot / "full-cold.first-exec"]),
        "full.cold.dockerReady": series([boot / "full-cold.docker-ready"]),
        "full.warm.start": series([cases / f"full-{i}-start.seconds" for i in full]),
        "full.warm.firstExec": series([boot / f"full-{i}.first-exec" for i in full]),
        "full.warm.dockerReady": series([boot / f"full-{i}.docker-ready" for i in full]),
        "full.stop": series([cases / f"full-{i}-stop.seconds" for i in full]),
        "lean.cold.start": series([cases / "lean-cold-start.seconds"]),
        "lean.cold.firstExec": series([boot / "lean-cold.first-exec"]),
        "lean.warm.start": series([cases / f"lean-{i}-start.seconds" for i in full]),
        "lean.warm.firstExec": series([boot / f"lean-{i}.first-exec" for i in full]),
        "lean.stop": series([cases / f"lean-{i}-stop.seconds" for i in full]),
    }
    require(all(code(f"full-{i}-start") == "0" and code(f"full-{i}-stop") == "0"
                and code(f"lean-{i}-start") == "0" and code(f"lean-{i}-stop") == "0" for i in full),
            "every measured stop and start succeeded")
    require(code("lean-create") == "0" and code("lean-cold-start") == "0" and code("lean-rm") == "0",
            f"the lean VM: {text('lean-create.err')} {text('lean-cold-start.err')} {text('lean-rm.err')}")
    require(js("cycle1-inspect.out").get("observedState") == "Running",
            f"the first warm cycle restores Running: {js('cycle1-inspect.out').get('observedState')}")

    # systemd-analyze: "Startup finished in 1.2s (kernel) + 3.4s (userspace) = 4.6s".
    def duration(token):
        total = 0.0
        for amount, unit in re.findall(r"([\d.]+)(min|ms|s)", token):
            total += float(amount) * {"min": 60, "s": 1, "ms": 0.001}[unit]
        return round(total, 3)

    analyses = {}
    for name in ["full-cold"] + [f"full-{i}" for i in full]:
        line = next((l for l in (boot / f"{name}.analyze").read_text(errors="replace").splitlines()
                     if l.startswith("Startup finished")), "") if (boot / f"{name}.analyze").exists() else ""
        parts = {label: duration(value) for value, label in re.findall(r"((?:[\d.]+(?:min|ms|s) ?)+) \((\w+)\)", line)}
        total = re.search(r"= ((?:[\d.]+(?:min|ms|s) ?)+)", line)
        # The guest's systemd may see no kernel timestamps; then only the
        # userspace part is printed, without a total.
        require(bool(parts), f"systemd-analyze recorded for {name}: {line!r}")
        analyses[name] = {**parts, "total": duration(total.group(1)) if total else round(sum(parts.values()), 3)}
    for key in sorted({k for a in analyses.values() for k in a}):
        values = [a[key] for name, a in analyses.items() if name != "full-cold" and key in a]
        if values:
            measures[f"full.warm.systemd.{key}"] = values
    blame = (boot / "full-cold.blame").read_text(errors="replace") if (boot / "full-cold.blame").exists() else ""
    require("docker.service" in blame, "systemd-analyze blame and the docker critical chain were recorded")

    # Where a start's time goes: from the accepted start to the worker
    # process's own start time (manager-side preparation), then to the
    # completed start (worker, VM boot and guest readiness). The run's process
    # start identity is "seconds:microseconds" since the epoch.
    def epoch(value):
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()

    database = sqlite3.connect(f"file:{evidence / 'state' / 'state.sqlite3'}?mode=ro", uri=True)
    rows = database.execute(
        """SELECT v.name, o.created_at, o.completed_at, r.owner_start_identity
           FROM operations o JOIN vms v ON v.id = o.vm_id
           JOIN runs r ON r.vm_id = o.vm_id AND r.started_at >= o.created_at AND r.started_at <= o.completed_at
           WHERE o.kind = 'vm.start' AND o.state = 'succeeded' ORDER BY o.created_at""").fetchall()
    phases = {}
    for name, created, completed, identity in rows:
        seconds_part, micro = identity.split(":")
        worker = int(seconds_part) + int(micro) / 1e6
        profile = "full" if name == "dev" else "lean"
        phases.setdefault(f"{profile}.start.managerBeforeWorker", []).append(round(worker - epoch(created), 3))
        phases.setdefault(f"{profile}.start.workerToReady", []).append(round(epoch(completed) - worker, 3))
    require(len(phases.get("full.start.managerBeforeWorker", [])) >= cycles + 1
            and len(phases.get("lean.start.managerBeforeWorker", [])) >= cycles + 1,
            f"a start breakdown for every measured start: { {k: len(v) for k, v in phases.items()} }")
    measures.update(phases)
    samples = sorted(p.name for p in boot.glob("*-manager.sample"))

    summaries = {name: summary(values) for name, values in measures.items()}
    budgets = {  # F11 release budgets (p95, seconds); R03 owns the release claim
        "full.warm.start": 1.0, "full.stop": 5.0, "lean.warm.start": 1.5, "lean.stop": 0.25}
    comparison = {name: {"p95": summaries[name]["p95"], "budget": limit,
                         "withinBudget": summaries[name]["p95"] <= limit} for name, limit in budgets.items()}
    stats = {name: js(f"stats-{name}.out").get("host") for name in ("full", "lean")}
    require(all(stats.values()), f"stats for both VMs: {stats}")
    report = {"cycles": cycles, "summaries": summaries, "systemdAnalyze": analyses,
              "f11Observation": comparison, "overBudget": sorted(n for n, c in comparison.items() if not c["withinBudget"]),
              "stats": stats, "managerSamples": samples,
              "note": "CLI wall-clock observations from a test installation; too few samples for a p95 claim. R03 owns the release claim."}
    (evidence / "measurements.json").write_text(json.dumps(report, indent=2))
    durations = {name: (summaries[name]["median"], summaries[name]["p95"]) for name in budgets}
    print(f"W09B3 validation passed: {count} checks; (median, p95) {durations}; over F11 budget: {report['overBudget']}")


if __name__ == "__main__":
    main()
