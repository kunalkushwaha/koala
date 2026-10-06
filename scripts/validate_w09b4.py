#!/usr/bin/env python3
"""Independent checks over W09B4 evidence: an agent workload with a granted
host service, a login-keychain secret delivered only where granted, terminal
and pipeline bytes, registry login/pull/logout, keychain cleanup and canary
scans (W06D's real-manager evidence)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    cases = evidence / "cases"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W09B4 validation failed: {message}")

    def raw(name):
        path = cases / name
        return path.read_bytes() if path.exists() else b""

    def text(name):
        return raw(name).decode(errors="replace")

    def code(name):
        return text(f"{name}.exit").strip()

    def js(path):
        try:
            return json.loads(Path(path).read_text() or "null") or {}
        except (OSError, json.JSONDecodeError):
            return {}

    def requests(name):
        path = evidence / f"{name}.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []

    digest = (evidence / "secret-sha256.txt").read_text().strip()

    # W06D AC1 / AC2 (part): the secret in the login keychain through the CLI.
    require(code("secret-set") == "0", f"secret set: {text('secret-set.err')}")
    meta = js(cases / "secret-inspect.out")
    require(code("secret-inspect") == "0" and meta.get("byteCount", 0) > 0 and "value" not in meta,
            f"secret inspect shows metadata only: {meta}")
    require(text("keychain-secret-during.txt").strip() == "present", "the secret is a login-keychain item")

    # AC1: only the granted host service.
    require(all(code(n) == "0" for n in ("create-agent", "start-agent", "create-other", "start-other")),
            f"VMs: {text('start-agent.err')} {text('start-other.err')}")
    granted = requests("granted")
    require(code("agent-run") == "0" and any(r["method"] == "GET" and r["path"] == "/task" for r in granted)
            and any(r["method"] == "POST" and r["path"] == "/result" for r in granted),
            f"the agent fetched a task and posted its result: {text('agent-run.err')} {granted}")
    require(text("deny-internet.out").strip() == "denied", f"internet denied: {text('deny-internet.out')}")
    require(text("deny-port.out").strip() == "denied", f"ungranted port denied: {text('deny-port.out')}")
    require(text("deny-lan.out").strip() == "denied", f"host LAN denied: {text('deny-lan.out')}")
    require(requests("ungranted") == [], f"the ungranted service saw no request: {requests('ungranted')}")

    # AC2: delivered where granted, nowhere else, never in the clear.
    result = next((r["body"] for r in granted if r["method"] == "POST"), "")
    require(result == f"task=task-42&file={digest}&env={digest}",
            f"the granted file and variable carry the secret (hashes match): {result}")
    require(text("other-secret.out").split() == ["file-absent", "env-absent"],
            f"no delivery without a grant: {text('other-secret.out')}")
    scan = js(evidence / "canary-scan.json")
    require(scan.get("scannedFiles", 0) > 50 and scan.get("psScanned") and scan.get("hits") == [],
            f"no canary in evidence, state, logs, runtime or process arguments: {scan}")

    # AC3: terminal and pipeline bytes.
    require(code("pipes") == "4" and raw("pipes.out") == b"OUT\x1b[31mred\x00\x01\n"
            and b"ERR\x1b[0m\x02\n" in raw("pipes.err") and b"ERR" not in raw("pipes.out"),
            f"pipes keep stdout and stderr separate and exact: {raw('pipes.out')!r}")
    pty = js(cases / "pty.json")
    require(pty.get("exit") == 3 and "OUT\x1b[31mred" in pty.get("output", "") and "ERR\x1b[0m" in pty.get("output", ""),
            f"the PTY carries both streams unchanged: {pty}")

    # AC4: registry login, private pull, logout, refused.
    require(code("registry-login") == "0" and len(text("registry-login.id").strip()) == 36,
            f"registry login: {text('registry-login.err')}")
    require(text("keychain-login-during.txt").strip() == "present", "the login is a login-keychain item")
    require(code("pull-private") == "0", f"a private pull with the login: {text('pull-private.err')}")
    require(code("registry-logout") == "0", f"logout: {text('registry-logout.err')}")
    require(code("pull-after-logout") != "0" and "NOT_FOUND" in text("pull-after-logout.out"),
            f"the pull is refused after logout, the login not found: {text('pull-after-logout.out')}")

    # AC5: cleanup verified.
    require(code("secret-rm") == "0" and code("secret-inspect-after") != "0"
            and "NOT_FOUND" in text("secret-inspect-after.err"), f"the secret is gone (API): {text('secret-inspect-after.err')}")
    require((evidence / "keychain-after.txt").read_text().strip() == "", "no Koala keychain item of this run remains (security)")
    require(not (evidence / "keychain-leftovers.txt").exists(), "the exit trap found no leftover")
    require(all(code(n) == "0" for n in ("stop-agent", "stop-other", "rm-agent", "rm-other")), "VMs stopped and removed")
    require(js(cases / "list-final.out").get("items") == [], "no VM remains")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"W09B4 validation passed: {count} checks")


if __name__ == "__main__":
    main()
