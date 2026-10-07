#!/usr/bin/env python3
"""Independent checks over scripts/test-w01f.sh evidence (W01F)."""
import json
import sys
from pathlib import Path

MARKER = "koala-image-marker-v1"


def main():
    evidence = Path(sys.argv[1]); cases = evidence / "cases"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W01F validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name): return text(f"{name}.exit").strip()

    def both(name): return text(f"{name}.out") + text(f"{name}.err")

    def ok(name): return code(name) == "0"

    # AC1: an environment VM runs on its image's filesystem.
    require(ok("system-start") and ok("volume") and ok("env-create") and ok("env-start"),
            f"environment VM up: {both('env-create')}{both('env-start')}")
    require(ok("env-marker") and text("env-marker.out").strip() == MARKER,
            f"/bin/cat of an image-only file: {both('env-marker')}")
    written = text("env-write.out")
    require(ok("env-write") and "control-present" in written and "control-readonly" in written
            and "control-writable" not in written, f"Koala's control root is present and read-only: {both('env-write')}")
    require(ok("cp-in") and ok("cp-in-read") and text("cp-in-read.out").strip() == "host-to-guest-w01f",
            f"cp into the VM: {both('cp-in')}{both('cp-in-read')}")
    require(ok("cp-out") and text("marker-out.txt").strip() == MARKER, f"cp out of the image: {both('cp-out')}")
    require(ok("env-stop") and ok("env-start-2") and ok("env-persisted")
            and text("env-persisted.out").split() == ["persisted-w01f", "volume-w01f"],
            f"writes in the image root and the volume survive a restart: {both('env-persisted')}")

    # AC2: a service runs the image's program; generation 2 still boots the image.
    require(ok("svc-create") and ok("svc-start"), f"service up: {both('svc-create')}{both('svc-start')}")
    require(f"marked-service: {MARKER} gen1" in text("svc-logs.out"), f"the image's script is the primary: {both('svc-logs')}")
    require(ok("svc-stop") and ok("svc-update"), f"update: {both('svc-update')}")
    inspect = json.loads(text("svc-inspect.out") or "{}")
    generation = inspect.get("specGeneration") or inspect.get("generation") or inspect.get("spec", {}).get("generation")
    require(generation == 2 or '"specGeneration":2' in text("svc-inspect.out").replace(" ", ""),
            f"the service is on generation 2: {text('svc-inspect.out')[:300]}")
    require(ok("svc-start-2") and f"marked-service: {MARKER} gen2" in text("svc-logs-2.out"),
            f"generation 2 boots the image with the new environment: {both('svc-start-2')}{both('svc-logs-2')}")

    # AC3 (in this harness): the job path is unchanged.
    require(ok("job") and text("job.out").strip() == MARKER, f"a job sees its image: {both('job')}")
    require(all(ok(n) for n in ("stop-envm", "rm-envm", "stop-svc", "rm-svc", "volume-rm", "system-stop-1")),
            "the fixture VMs and volume are removed")

    # AC1 (real network): alpine:3 as an environment VM.
    require(ok("system-start-2") and ok("alp-create") and ok("alp-start"), f"alpine VM up: {both('alp-create')}{both('alp-start')}")
    release = text("alp-release.out").strip()
    require(ok("alp-release") and release.startswith("3."), f"/etc/alpine-release: {both('alp-release')}")
    require(ok("alp-apk") and text("alp-apk.out").startswith("apk-tools"), f"apk runs: {both('alp-apk')}")
    require(ok("alp-env") and "PATH=" in text("alp-env.out"), f"/usr/bin/env runs: {both('alp-env')}")
    items = json.loads(text("list-final.out") or "{}").get("items")
    require(ok("alp-rm") and items == [], f"no VM remains: {items}")
    require(ok("system-stop-2") and (evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"W01F validation passed: {count} checks (alpine {release})")


if __name__ == "__main__":
    main()
