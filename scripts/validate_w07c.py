#!/usr/bin/env python3
"""Independent checks over W07C evidence: CLI and curl journeys, restart
during wait, refusals, runtime update/failed boot/rollback, terminal and
pipeline rendering, against the launchd-installed manager."""
import json
import sqlite3
import sys
from pathlib import Path


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W07C validation failed: {message}")


def without_name(spec):
    return {key: value for key, value in spec.items() if key != "name"}


def main():
    evidence = Path(sys.argv[1])
    cli, api = evidence / "cli", evidence / "api"
    checks = Checks()

    def out(name): return (cli / f"{name}.out").read_text()
    def err(name): return (cli / f"{name}.err").read_text()
    def code(name): return int((cli / f"{name}.exit").read_text())
    def js(name): return json.loads(out(name))
    def status(name): return int((api / f"{name}.status").read_text())
    def body(name): return json.loads((api / f"{name}.json").read_text())

    runtimes = json.loads((evidence / "runtimes.json").read_text())
    checks.require(code("start") == 0, "system start")

    # AC1: file, flags and curl produce the same normalized authority.
    checks.require(code("full-file") == 0 and code("full-flags") == 0 and code("lean-flags") == 0,
                   "CLI creations succeed")
    for name in ["full-curl", "lean-curl"]:
        checks.require(status(name) == 202 and body(f"{name}-op")["state"] == "succeeded",
                       f"{name} created through curl")
    full = {name: js(f"inspect-{name}") for name in ["full-file", "full-curl", "full-flags"]}
    lean = {name: js(f"inspect-{name}") for name in ["lean-flags", "lean-curl"]}
    for group in [full, lean]:
        specs = [without_name(vm["spec"]) for vm in group.values()]
        checks.require(all(spec == specs[0] for spec in specs), f"normalized specs match {list(group)}")
        checks.require(len({vm["id"] for vm in group.values()}) == len(group), "distinct VM identities")
        for name, vm in group.items():
            checks.require(vm["name"] == name and vm["spec"]["name"] == name, f"{name} names itself")
    checks.require(full["full-file"]["spec"]["profile"] == "full"
                   and full["full-file"]["spec"]["runtime"]["bundleDigest"] == runtimes["fullInitial"],
                   "catalog default: full profile on the initial full runtime")
    checks.require(lean["lean-flags"]["spec"]["profile"] == "lean"
                   and lean["lean-flags"]["spec"]["resources"] == {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024}
                   and lean["lean-flags"]["spec"]["runtime"]["bundleDigest"] == runtimes["leanInitial"],
                   "explicit lean overrides recorded")
    checks.require(code("lean-start") == 0 and code("lean-stop") == 0, "lean environment boots and stops")
    job = body("job-op")
    checks.require(status("job") == 202 and job["state"] == "succeeded"
                   and job["result"]["executionState"] == "completed"
                   and job["result"]["executionReason"] == "exited"
                   and status("job-exec") == 200 and body("job-exec").get("exitCode") == 0
                   and job["result"]["vmState"] == "Deleted", f"lean job ran and was removed {job}")

    # AC2: lost receipt, stale ETag, collisions, pairing, restart during wait.
    replay = body("full-curl-replay")
    checks.require(replay["operationId"] == body("full-curl")["operationId"] and replay.get("replayed") is True,
                   f"a keyed replay returns the original operation {replay}")
    checks.require(code("collision") == 1 and "409 CONFLICT" in err("collision"), "name collision is 409")
    checks.require(code("bad-pair") == 1 and "IMAGE_INCOMPATIBLE" in out("bad-pair"),
                   "catalog full image with lean profile refused")
    bad_oci = body("bad-pair-oci-op")
    checks.require(bad_oci["state"] == "failed" and bad_oci.get("errorCode") == "IMAGE_INCOMPATIBLE",
                   f"OCI image with full profile refused {bad_oci}")
    for name in ["stale-start", "stale-spec"]:
        checks.require(status(name) == 412 and body(name)["error"]["code"] == "STALE_GENERATION",
                       f"{name} refused as stale")
    workers_before = (evidence / "workers-before-kill.txt").read_text().split()
    workers_after = (evidence / "workers-after-kill.txt").read_text().split()
    checks.require(len(workers_before) == 1 and workers_after == workers_before,
                   "the booting worker survives the manager kill")
    wait_err = (cli / "restart-wait.err").read_text()
    checks.require(int((cli / "restart-wait.exit").read_text()) == 0
                   and "still waiting" in wait_err and (cli / "restart-wait.out").read_text().startswith("succeeded "),
                   f"the CLI wait reconnects and reports the original start {wait_err}")
    after = js("after-restart")
    checks.require(after["observedState"] == "Running", "running after the restart")
    first, again = body("start-key"), body("start-key-replay")
    checks.require(status("start-key") in (200, 202) and first["operationId"] == again["operationId"]
                   and again.get("replayed") is True, "keyed start replays")

    # AC3: stopped-only update, failed boot, explicit rollback.
    checks.require(code("update-running") == 1 and "409 INVALID_STATE" in err("update-running"),
                   "update refused while running")
    for name in ["stop-1", "update", "start-updated", "stop-2", "update-failed", "rollback",
                 "start-rollback", "stop-3"]:
        checks.require(code(name) == 0, f"{name} succeeds: {err(name)}")
    checks.require(code("start-failed") == 1 and out("start-failed").startswith("failed "), "the junk runtime fails to boot")
    image = full["full-file"]["spec"]["image"]
    updated, failed, rolled = js("inspect-updated"), js("inspect-failed"), js("inspect-rollback")
    checks.require(updated["observedState"] == "Running"
                   and updated["spec"]["runtime"]["bundleDigest"] == runtimes["fullUpdate"],
                   "running on the updated runtime")
    checks.require(failed["observedState"] == "Failed"
                   and failed["spec"]["runtime"]["bundleDigest"] == runtimes["fullFailed"],
                   "failed on the broken runtime")
    checks.require(rolled["observedState"] == "Running"
                   and rolled["spec"]["runtime"]["bundleDigest"] == runtimes["fullUpdate"],
                   "running again after rollback")
    checks.require(all(vm["spec"]["image"] == image for vm in [updated, failed, rolled]),
                   "image identity unchanged by runtime updates")
    checks.require(all(vm["id"] == full["full-file"]["id"] for vm in [after, updated, failed, rolled]),
                   "one VM identity throughout")
    disks = (evidence / "disk-identity.txt").read_text().split()
    checks.require(len(disks) == 2 and disks[0] == disks[1] and disks[0] != "absent",
                   f"writable disk identity preserved {disks}")
    exported = js("export")
    checks.require(exported["kind"] == "VirtualMachine" and exported["spec"]["image"] == image
                   and exported["spec"]["runtime"]["bundleDigest"] == runtimes["fullUpdate"]
                   and "observedState" not in out("export") and "id" not in exported,
                   "export pins image and runtime without observations")

    # One run per accepted boot; no duplicate start from the reconnecting wait.
    database = sqlite3.connect(evidence / "state.sqlite3")
    runs = database.execute("SELECT COUNT(*) FROM runs WHERE vm_id=?", (full["full-file"]["id"],)).fetchone()[0]
    checks.require(runs == 4, f"exactly four runs for four boots, got {runs}")
    starts = database.execute(
        "SELECT state FROM operations WHERE kind='vm.start' AND vm_id=?", (full["full-file"]["id"],)).fetchall()
    checks.require(sorted(state for (state,) in starts).count("succeeded") == 4, f"vm.start outcomes {starts}")

    # AC4: terminal and pipeline output.
    pipe = out("list-pipe")
    tty = (cli / "list-tty.raw").read_bytes().replace(b"\r\n", b"\n").decode()
    checks.require(pipe.splitlines()[0].split() == ["ID", "NAME", "MODE", "STATE", "GEN"], "table header")
    for name in ["full-file", "full-curl", "full-flags", "lean-flags", "lean-curl"]:
        checks.require(name in pipe and name in tty, f"{name} listed on both outputs")
    listed = js("list-json")["items"]
    checks.require({item["name"] for item in listed} == set(full) | set(lean), "JSON list is the VM set")
    checks.require(err("list-json") == "" and err("list-pipe") == "", "nothing on stderr for lists")
    curl_list = body("list-curl")["items"]
    checks.require({item["id"] for item in curl_list} == {item["id"] for item in listed}, "CLI list matches curl")
    hostile_tty = (cli / "hostile-tty.raw").read_bytes()
    checks.require(code("hostile-pipe") == 1 and b"\x1b" not in err("hostile-pipe").encode()
                   and b"\x07" not in err("hostile-pipe").encode() and out("hostile-pipe") == "",
                   "hostile text escaped in a pipeline")
    checks.require(b"\x1b]0;owned" not in hostile_tty and b"\x07" not in hostile_tty
                   and b"404 NOT_FOUND" in hostile_tty, "hostile text never reaches the terminal")

    for name in ["full-file", "full-curl", "full-flags", "lean-flags", "lean-curl"]:
        checks.require(code(f"rm-{name}") == 0, f"{name} removed")
    checks.require(code("stop-final") == 0, "system stop")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    print(f"W07C validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
