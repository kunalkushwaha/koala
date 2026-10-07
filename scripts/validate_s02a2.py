#!/usr/bin/env python3
"""Independent checks over scripts/test-s02a2.sh evidence (S02A2)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1]); cases = evidence / "cases"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"S02A2 validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace").strip() if path.exists() else ""

    require(text("install.exit") == "0" and '"action":"installed"' in text("install.out"),
            f"the archive installs: {text('install.err')[-400:]}")
    require(text("info-before.exit") == "0", "the manager answers before the requests")
    before = (evidence / "pid-before.txt").read_text().strip()
    require(before.isdigit(), f"the manager has a PID: {before!r}")
    for name in ("vm-deep", "vm-deep-objects", "credential-deep", "vm-depth-70"):
        require(text(f"{name}.exit") == "0", f"{name}: the manager answered (curl: {text(name + '.err')})")
        require(text(f"{name}.status") == "400", f"{name}: status {text(name + '.status')}, expected 400")
        body = json.loads(text(f"{name}.json") or "{}")
        code = (body.get("error") or {}).get("code") or body.get("code")
        require(code == "INVALID_ARGUMENT", f"{name}: error code {code}: {body}")
    after = (evidence / "pid-after.txt").read_text().strip()
    require(after == before, f"the same manager process is still running: {before} then {after}")
    require(text("info-after.exit") == "0" and text("list-after.exit") == "0", "the manager still answers")
    require(text("uninstall.exit") == "0", f"the temporary root is purged: {text('uninstall.err')}")
    require((evidence / "managers-final.txt").read_text().strip() == "", "no manager remains")
    print(f"S02A2 validation passed: {count} checks (manager PID {before} survived 4 nested bodies)")


if __name__ == "__main__":
    main()
