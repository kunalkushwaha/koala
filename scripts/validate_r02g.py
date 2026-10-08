#!/usr/bin/env python3
"""Independent checks over scripts/test-r02g.sh evidence (R02G)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1]); cases = evidence / "cases"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"R02G validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace").strip() if path.exists() else ""

    def ok(name):
        require(text(f"{name}.exit") == "0", f"{name} succeeds: {text(name + '.err')[-400:]}")

    old_version, new_version = text("old-version.out"), text("new-version.out")
    require(old_version.startswith("koala ") and new_version.startswith("koala ") and old_version != new_version,
            f"two different versions: {old_version!r}, {new_version!r}")
    for name in ("old-install", "old-volume", "old-volumes", "new-install", "new-info", "new-volumes"):
        ok(name)
    require('"action":"installed"' in text("old-install.out"), f"the old release installs: {text('old-install.out')}")
    require('"action":"upgraded"' in text("new-install.out") or '"action":"installed"' in text("new-install.out"),
            f"the new release installs over it: {text('new-install.out')}")
    require("r02g-keep" in text("old-volumes.out"), "the volume exists before the upgrade")
    require("r02g-keep" in text("new-volumes.out"), "the volume survives the upgrade")
    info = text("new-info.out")
    require(new_version.split(" ", 1)[1] in info, f"the running manager reports the new version: {info[:400]}")
    old_pid = (evidence / "pid-old.txt").read_text().strip()
    new_pid = (evidence / "pid-new.txt").read_text().strip()
    require(old_pid.isdigit() and new_pid.isdigit() and old_pid != new_pid,
            f"the upgrade restarted the manager: {old_pid} then {new_pid}")
    require(text("deep.exit") == "0" and text("deep.status") == "400",
            f"the new manager answers a nested body with 400: curl {text('deep.exit')} {text('deep.err')}, "
            f"status {text('deep.status')}")
    body = json.loads(text("deep.json") or "{}")
    require((body.get("error") or {}).get("code") == "INVALID_ARGUMENT", f"error code: {body}")
    require((evidence / "pid-after.txt").read_text().strip() == new_pid, "the new manager is still running")
    ok("new-volume-rm")
    ok("uninstall")
    require((evidence / "managers-final.txt").read_text().strip() == "", "no manager remains")
    print(f"R02G validation passed: {count} checks ({old_version} -> {new_version})")


if __name__ == "__main__":
    main()
