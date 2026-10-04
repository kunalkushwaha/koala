#!/usr/bin/env python3
"""Independent checks over W07B3B evidence: CLI system control through the
installed launchd job, configuration, export, images and runtime commands."""
import json
import sys
from pathlib import Path


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W07B3B validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    cli = evidence / "cli"
    checks = Checks()

    def out(name): return (cli / f"{name}.out").read_text()
    def err(name): return (cli / f"{name}.err").read_text()
    def code(name): return int((cli / f"{name}.exit").read_text())
    def js(name): return json.loads(out(name))

    before = js("info-before")
    checks.require(before["installation"]["verified"] is True and before["manager"] is None,
                   f"installed, not running {before}")
    checks.require(code("start") == 0 and "manager running" in out("start"), "system start kickstarts the job")
    checks.require(code("start-again") == 0 and "already running" in out("start-again"), "start is idempotent")
    checks.require(code("create") == 0 and code("vm-start") == 0, "VM created and started")
    checks.require(code("stop-refused") == 1 and "live VMs" in err("stop-refused")
                   and "full-box" in err("stop-refused"), "stop refused with a live VM")
    checks.require(code("stop-vms") == 0 and "manager stopped" in out("stop-vms"),
                   "--stop-vms stops the VM, then the manager")
    stopped = js("info-stopped")
    checks.require(stopped["manager"] is None and stopped["installation"]["verified"] is True,
                   "the manager is down, the installation intact")
    launchd = (evidence / "launchd-after-stop.txt").read_text()
    checks.require("state = running" not in launchd, "launchd reports the job not running")

    checks.require(code("start-tampered") == 1 and "not dev.koala.manager" in err("start-tampered")
                   or code("start-tampered") == 1 and "private executable" in err("start-tampered"),
                   f"a tampered executable is refused: {err('start-tampered')}")
    checks.require(code("start-writable") == 1 and "private regular file" in err("start-writable"),
                   "a group-writable plist is refused")
    checks.require(code("start-restored") == 0, "the restored installation starts")

    checks.require(code("validate-good") == 0 and "valid VirtualMachine" in out("validate-good"), "validate")
    checks.require(code("validate-bad") == 1 and "invalid configuration at /spec/image" in err("validate-bad"),
                   f"invalid files point at the issue: {err('validate-bad')}")
    exported = json.loads(out("export"))
    spec = exported["spec"]
    checks.require(exported["kind"] == "VirtualMachine" and spec["image"]["digest"].startswith("sha256:")
                   and spec["runtime"]["bundleDigest"].startswith("sha256:") and "profile" in spec
                   and "resources" in spec, "export pins image, runtime, profile and resources")
    checks.require(code("validate-export") == 0, "the export is a valid configuration file")
    checks.require(js("inspect-json")["spec"] == spec, "export equals the stored spec")
    checks.require(code("runtime-refused") == 1 and "error 4" in err("runtime-refused"),
                   f"an unknown runtime is refused {err('runtime-refused')}")
    checks.require(code("pull") == 0 and out("pull").startswith("succeeded"), "image pull completes")
    checks.require(code("pull-hostile") == 1 and out("pull-hostile").startswith("failed"),
                   "a hostile image fails its operation")
    images = json.dumps(js("images"))
    checks.require("prepared/demo" in images, "the pulled image is listed")
    checks.require(code("prune") == 0, "prune completes")
    checks.require(code("rm") == 0 and code("stop-final") == 0, "cleanup")
    checks.require(js("info-final")["manager"] is None, "manager stopped at the end")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    print(f"W07B3B validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
