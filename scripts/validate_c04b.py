#!/usr/bin/env python3
"""Independent checks over scripts/test-c04b.sh evidence (C04B)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1]); cases = evidence / "cases"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"C04B validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name): return text(f"{name}.exit").strip()

    def both(name): return text(f"{name}.out") + text(f"{name}.err")

    audit = [json.loads(line) for line in (evidence / "registry-audit.jsonl").read_text().splitlines() if line]
    public = [r for r in audit if "/public/busybox/" in r["path"] or r["path"] == "/token"]

    # AC1 (fixture): a challenging public repository without a login.
    require(code("system-start") == "0", f"manager: {both('system-start')}")
    require(code("public-pull") == "0" and "succeeded" in text("public-pull.out"), f"public pull: {both('public-pull')}")
    require(any(r["path"] == "/token" and r["status"] == 200 and not r["authorizationPresent"] for r in public),
            "an anonymous token was issued (no Authorization on the token request)")
    require(any("/public/busybox/manifests/" in r["path"] and r["status"] == 401 for r in public),
            "the public repository challenged the first request")

    # AC2: a private repository still needs a login.
    require(code("private-refused") != "0" and "UNAUTHORIZED" in both("private-refused"),
            f"a private pull without a login is refused: {both('private-refused')}")

    # AC3: a revoked token is refreshed once.
    tokens = [r for r in audit if r["path"] == "/token" and r["status"] == 200]
    require(code("public-pull-refreshed") == "0" and "succeeded" in text("public-pull-refreshed.out"),
            f"the pull after revocation succeeds: {both('public-pull-refreshed')}")
    require(len(tokens) >= 2, f"a second anonymous token was fetched: {len(tokens)}")

    # AC1 (real network): Docker Hub and ghcr.io without a login, and a VM.
    require(code("system-start-2") == "0", f"manager (no pin): {both('system-start-2')}")
    require(code("hub-pull") == "0" and "succeeded" in text("hub-pull.out"), f"Docker Hub pull: {both('hub-pull')}")
    require(code("ghcr-pull") == "0" and "succeeded" in text("ghcr-pull.out"), f"ghcr.io pull: {both('ghcr-pull')}")
    require(code("hub-run") == "0" and "hub-ok" in text("hub-run.out") and "BusyBox" in text("hub-run.out"),
            f"a lean VM runs the Docker Hub image: {both('hub-run')}")
    items = json.loads(text("list-final.out") or "{}").get("items")
    require(items == [], f"the disposable VM is gone: {items}")
    require(code("system-stop-2") == "0", "manager stopped")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"C04B validation passed: {count} checks")


if __name__ == "__main__":
    main()
