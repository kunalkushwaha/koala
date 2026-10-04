#!/usr/bin/env python3
import hashlib
import json
import subprocess
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W05A2 validation failed: {message}")


def main():
    if len(sys.argv) != 5:
        raise SystemExit("usage: validate_w05a2.py EVIDENCE FIXTURE SUITE_RUNTIME PROBE_RUNTIME")
    evidence, fixture = Path(sys.argv[1]), Path(sys.argv[2])
    suite_runtime, probe_runtime = sys.argv[3], sys.argv[4]
    checks = Checks()

    # Every real suite run used its own profile, bound to its bootstrap.
    runs = sorted((evidence / "suite-runs").iterdir())
    profiles = {}
    for run in runs:
        plan = json.loads((run / "plan.json").read_text())
        profiles[plan["profile"]] = run
        profile = (run / "sandbox.sb").read_bytes()
        bootstrap = json.loads((run / "bootstrap.json").read_text())
        checks.require(bootstrap["sandbox"]["mechanism"] == "seatbelt-per-run"
                       and bootstrap["sandbox"]["profileSHA256"]
                       == hashlib.sha256(profile).hexdigest(), f"{run.name} digest binding")
        text = profile.decode()
        checks.require(text.startswith("(version 1)\n(deny default)\n"), f"{run.name} deny default")
        checks.require("network" not in text and "SecurityServer" not in text,
                       f"{run.name} grants no network or Keychain service")
        checks.require(f"(subpath \"/private{suite_runtime}/{run.name}\")" in text,
                       f"{run.name} run directory is the only writable subtree")
        checks.require("/blobs/sha256/" not in plan["rootFilesystemPath"]
                       and plan["rootFilesystemPath"].endswith(
                           ("/runtime-root.ext4", "/workload-root.ext4")),
                       f"{run.name} rootfs is a per-run clone")
        writable_block = text.split("(allow file-read* file-write-data file-test-existence", 1)[1]
        writable_block = writable_block.split("\n(allow", 1)[0]
        checks.require("/blobs/sha256/" not in writable_block,
                       f"{run.name} grants no write to a shared bundle blob")
        stderr = run / "worker.stderr"
        checks.require(stderr.exists() and stderr.stat().st_size == 0,
                       f"{run.name} worker reported no fatal error")
        kinds = [json.loads(line)["kind"] for line in (run / "events.jsonl").read_text().splitlines()]
        checks.require("ready" in kinds and "execution-result" in kinds and "stopped" in kinds,
                       f"{run.name} booted, ran and stopped under the sandbox")
    checks.require(set(profiles) == {"lean", "full"}, "lean and full boots both sandboxed")

    # Live kernel decisions.
    probe = json.loads((evidence / "probe" / "sandbox-probe.json").read_text())
    checks.require(probe["workerSandboxed"] and probe["holderSandboxed"], "processes sandboxed")
    checks.require(not probe["managerSandboxed"], "probe ran from the unsandboxed manager")
    checks.require(probe["bootstrapProfileSHA256"] == probe["appliedProfileSHA256"]
                   == hashlib.sha256(probe["profile"].encode()).hexdigest(),
                   "running worker uses the bootstrap-named profile")
    decisions = {d["name"]: d for d in probe["decisions"]}
    required_denials = [
        "own-ro-volume-write", "shared-kernel-write", "shared-initfs-write",
        "own-private-disk-unlink", "other-vm-private-disk-read",
        "other-vm-run-directory-read", "runtime-root-list", "koala-state-read",
        "home-read", "ssh-read", "keychain-read", "security-server", "keychain-sharing",
        "ro-share-write", "ro-share-create", "share-sibling-read", "share-parent-list",
    ]
    required_allows = [
        "own-private-disk-write", "own-rw-volume-write", "own-ro-volume-read",
        "own-run-directory-write", "vz-service", "ro-share-read", "rw-share-write",
        "rw-share-create",
    ]
    for name in required_denials:
        checks.require(decisions[name]["decision"] == "deny", f"kernel denies {name}")
    for name in required_allows:
        checks.require(decisions[name]["decision"] == "allow", f"kernel allows {name}")
    checks.require(len(decisions) == len(required_denials) + len(required_allows),
                   "no unexpected probe")

    # Shared, content-addressed blobs are byte-identical after all runs.
    for line in (evidence / "blob-hashes.txt").read_text().splitlines():
        digest, path = line.split(None, 1)
        checks.require(Path(path).name == digest, f"blob intact {Path(path).name[:12]}")

    processes = (evidence / "processes-final.txt").read_text()
    checks.require(suite_runtime not in processes and probe_runtime not in processes,
                   "no worker survives")
    signature = subprocess.run(["codesign", "--verify", "--strict", fixture],
                               capture_output=True)
    checks.require(signature.returncode == 0, "fixture signature")
    print(f"W05A2 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
