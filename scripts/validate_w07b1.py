#!/usr/bin/env python3
"""Independent checks over W07B1 evidence: raw HTTP responses of the VM
definition API, host storage listings and the state database."""
import json
import re
import sqlite3
import sys
from pathlib import Path


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W07B1 validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    api = evidence / "api"
    checks = Checks()

    def status(name):
        return int((api / f"{name}.status").read_text())

    def body(name):
        return json.loads((api / f"{name}.json").read_text() or "null")

    def header(name, key):
        for line in (api / f"{name}.headers").read_text().splitlines():
            if line.lower().startswith(key.lower() + ":"):
                return line.split(":", 1)[1].strip()
        return None

    def error(name):
        return (body(name) or {}).get("error", {}).get("code")

    checks.require(body("volume-op")["state"] == "succeeded", "the named volume was created")
    # Create: keyed, replayed exactly, conflicting reuse refused, jobs refused.
    create, replay = body("create"), body("create-replay")
    checks.require(status("create") == 202 and create["kind"] == "vm.create"
                   and header("create", "Location") == f"/v1/operations/{create['operationId']}",
                   f"create accepted {create}")
    checks.require(status("create-replay") == 202 and replay["replayed"] is True
                   and replay["operationId"] == create["operationId"]
                   and replay["resourceId"] == create["resourceId"], "keyed replay returns the same VM")
    checks.require(status("create-conflict") == 409 and error("create-conflict") == "IDEMPOTENCY_CONFLICT",
                   "a reused key with a different body is refused")
    checks.require(status("create-job") == 400 and error("create-job") == "INVALID_SPEC"
                   and body("create-job")["error"]["details"]["pointer"] == "/mode", "jobs use /v1/jobs")
    vm = create["resourceId"]
    checks.require(body("create-op")["state"] == "succeeded"
                   and body("create-op")["result"]["vmId"] == vm, "creation completed")

    # List and inspect.
    items = body("list")["items"]
    checks.require([i["id"] for i in items] == [vm] and items[0]["observedState"] == "Stopped"
                   and items[0]["specGeneration"] == 1, f"list {items}")
    detail = body("inspect")
    etag1 = header("inspect", "ETag")
    checks.require(status("inspect") == 200 and detail["id"] == vm and detail["mode"] == "environment"
                   and detail["cleanupPolicy"] == "retain" and detail["observedState"] == "Stopped"
                   and re.fullmatch(r'"k1\.[A-Za-z0-9_-]{43}"', etag1 or ""), f"inspect {detail} {etag1}")
    spec = detail["spec"]
    checks.require(re.fullmatch(r"sha256:[0-9a-f]{64}", spec["image"]["digest"])
                   and re.fullmatch(r"sha256:[0-9a-f]{64}", spec["runtime"]["bundleDigest"])
                   and spec["volumes"] == [{"name": "cache", "destination": "/cache", "readOnly": False}],
                   "the stored spec pins image and runtime digests")

    # Spec replacement: preconditions, immutability, one generation per key.
    checks.require(status("spec-missing") == 412 and error("spec-missing") == "STALE_GENERATION",
                   "If-Match is required")
    checks.require(status("spec-stale") == 412, "a stale tag is refused")
    checks.require(status("spec-image") == 400 and body("spec-image")["error"]["details"]["pointer"] == "/image",
                   "the image is immutable")
    etag2 = header("spec", "ETag")
    checks.require(status("spec") == 202 and body("spec")["state"] == "succeeded" and etag2 and etag2 != etag1,
                   "valid replacement returns the next tag")
    checks.require(status("spec-replay") == 202 and body("spec-replay")["replayed"] is True
                   and body("spec-replay")["operationId"] == body("spec")["operationId"], "keyed replay")
    checks.require(status("spec-old-tag") == 412, "the previous tag is now stale")
    after = body("inspect-2")
    checks.require(after["specGeneration"] == 2 and header("inspect-2", "ETag") == etag2
                   and after["spec"]["resources"]["memoryMiB"] == 768
                   and after["spec"]["image"]["digest"] == spec["image"]["digest"],
                   "one new generation, digests unchanged")

    # Failed creation leaves a removable Failed VM.
    missing = body("missing-op")
    checks.require(missing["state"] == "failed" and missing["errorCode"] == "IMAGE_PREPARATION_FAILED",
                   f"failed creation reports a stable code {missing}")
    checks.require(status("inspect-missing") in (200, 404), "failed VM state is inspectable or absent")

    # Removal: precondition, completion, volumes survive, disks are deleted.
    checks.require(status("delete-stale") == 412, "stale delete refused")
    checks.require(status("delete") == 202 and body("delete-op")["state"] == "succeeded", "VM removed")
    checks.require(status("inspect-deleted") == 404, "a removed VM is not found")
    volumes = body("volumes")
    names = json.dumps(volumes)
    checks.require('"cache"' in names, f"the named volume survives removal {volumes}")
    recorded = status("inspect-missing") == 200
    if recorded:
        checks.require(body("inspect-missing")["observedState"] == "Failed"
                       and body("delete-missing-op")["state"] == "succeeded", "the failed VM was removable")
    else:
        checks.require(error("inspect-missing") == "NOT_FOUND",
                       "a failure before the VM row exists leaves no VM")
    checks.require(body("list-final")["items"] == [], "no VM remains")
    created = set((evidence / "storage-created.txt").read_text().split())
    before = set((evidence / "storage-before.txt").read_text().split())
    final = set((evidence / "storage-after.txt").read_text().split())
    vm_files = created - before
    checks.require(vm_files, "creation added host storage files")
    checks.require(any("cache" in f or "volume" in f for f in final) or len(final) > len(before),
                   "the volume's storage remains")
    removed = vm_files - final
    checks.require(removed, f"the VM's private disk files were deleted {sorted(vm_files)}")

    # Interrupted creation is settled by the restarted manager.
    interrupted = body("interrupted-op")
    settled = (interrupted["state"] == "succeeded" and status("inspect-interrupted") == 200
               and body("inspect-interrupted")["observedState"] == "Stopped") or (
        interrupted["state"] == "failed" and interrupted["errorCode"] == "VM_CREATE_INTERRUPTED"
        and (status("inspect-interrupted") == 404
             or body("inspect-interrupted")["observedState"] == "Failed"))
    checks.require(settled, f"interrupted creation is terminal and consistent {interrupted}")

    db = sqlite3.connect(evidence / "state.sqlite3")
    pending = db.execute("select count(*) from operations where state in ('pending','running')").fetchone()[0]
    checks.require(pending == 0, f"no operation left pending or running ({pending})")
    removes = db.execute("select count(*) from operations where kind='remove'").fetchone()[0]
    checks.require(removes == 1 + int(recorded), f"one remove operation per removed VM ({removes})")
    print(f"W07B1 validation passed: {checks.count} checks "
          f"(interrupted create: {interrupted['state']} {interrupted.get('errorCode') or ''})")


if __name__ == "__main__":
    main()
