#!/usr/bin/env python3
"""Independent checks over scripts/test-s02a2b1.sh evidence (S02A2B1)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1]); image = sys.argv[2]; cases = evidence / "cases"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S02A2B1 validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace").strip() if path.exists() else ""

    def ok(name):
        require(text(f"{name}.exit") == "0", f"{name} succeeds: {text(name + '.err')[-600:]}")

    ok("install")
    installed = json.loads(text("install.out"))
    require(installed.get("action") == "installed", f"a fresh install: {installed}")
    require(installed.get("runtimePulled") is True, "the runtime was pulled from the registry (ReleaseOCI.pull)")
    ok("pull")
    ok("images")
    require(image.split("/")[-1].split(":")[0] in text("images.out"), f"the image is listed: {text('images.out')[:400]}")
    ok("run")
    require(text("run.out") == "s02a2b1-ok", f"the job ran from the image: {text('run.out')!r} {text('run.err')[-400:]}")
    ok("uninstall")
    require((evidence / "managers-final.txt").read_text().strip() == "", "no manager remains")
    print(f"S02A2B1 validation passed: {count} checks (runtime from ghcr.io, {image} from Docker Hub)")


if __name__ == "__main__":
    main()
