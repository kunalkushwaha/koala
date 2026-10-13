#!/usr/bin/env python3
"""Independent checks over W09A3 evidence: registry login/logout and secret
set/inspect/rm through the real CLI, with planted canaries scanned in every
evidence file.

Usage: validate_w09a3.py EVIDENCE CANARIES_JSON REGISTRY_AUDIT
"""
import hashlib
import json
import sys
from pathlib import Path


def main():
    evidence, canaries_path, audit_path = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    cases = evidence / "cases"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W09A3 validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name):
        return text(f"{name}.exit").strip()

    def driven(name):
        path = cases / f"{name}.json"
        return json.loads(path.read_text()) if path.exists() else {}

    audit = [json.loads(line) for line in audit_path.read_text().splitlines()] if audit_path.exists() else []
    tokens = [r for r in audit if r["path"] == "/token" and r["status"] == 200 and r["authorizationPresent"]]

    # AC1: login (stdin and prompt), a credentialed pull, logout.
    login = text("login-stdin.err")
    require(code("login-stdin") == "0" and "logged in to" in login and "registry login " in login,
            f"registry login from stdin: {login}")
    view = json.loads(text("login-stdin.out") or "{}")
    require(view.get("state") == "completed" and view.get("username") == "developer" and "uploadId" in view,
            f"--json prints the completed upload view: {view}")
    require(code("pull-private") == "0", f"a private pull with the login succeeds: {text('pull-private.err')}")
    require(code("logout") == "0" and code("pull-after-logout") == "1",
            f"after logout the login is gone: {code('logout')} {code('pull-after-logout')} {text('pull-after-logout.err')}")
    prompt = driven("login-prompt")
    require(prompt.get("typed") and prompt.get("exit") == 0 and "logged in to" in prompt.get("terminal", ""),
            f"registry login through the no-echo prompt: {prompt.get('exit')} {prompt.get('terminal', '')[-200:]}")
    require(code("pull-prompted") == "0" and code("logout-prompted") == "0",
            f"the prompted login works for a pull: {text('pull-prompted.err')}")
    require(len(tokens) == 2, f"the registry saw exactly the two credentialed pulls: {len(tokens)} tokens")

    # AC2: secrets.
    metadata = json.loads(text("set-stdin.out") or "{}")
    require(code("set-stdin") == "0" and metadata.get("name") == "build-token" and metadata.get("byteCount") == 51,
            f"secret set from stdin keeps the bytes (51, trailing newline included): {metadata}")
    require(code("check-stdin") == "0", f"the file keychain holds exactly the stdin bytes: {text('check-stdin.err')}")
    first = json.loads(text("inspect-1.out") or "{}")
    require(code("inspect-1") == "0" and set(first) == {"name", "version", "updatedAt", "byteCount"},
            f"inspect shows metadata only: {first}")
    # W12: the readable secret view, as InspectRendererTests pins it.
    require("  version    " in text("inspect-human.out") and "51 bytes, never shown" in text("inspect-human.out"),
            "the human inspect view")
    typed = driven("set-prompt")
    require(typed.get("typed") and typed.get("exit") == 0 and "secret build-token version" in typed.get("terminal", ""),
            f"secret set through the no-echo prompt: {typed.get('terminal', '')[-200:]}")
    require(code("check-prompt") == "0", "the file keychain holds exactly the prompted bytes (line end dropped)")
    second = json.loads(text("inspect-2.out") or "{}")
    require(second.get("version") not in (None, first.get("version")) and second.get("byteCount") == 52,
            f"a second set is a new version: {first.get('version')} -> {second.get('version')}")
    require(code("rm") == "0" and code("inspect-gone") == "1" and "NOT_FOUND" in text("inspect-gone.err"),
            f"rm removes the secret: {text('inspect-gone.err')}")

    # AC4: usage errors exit 2 before any request.
    for name, needle in [("usage-registry", "registry is a host"), ("usage-name", "secret name"),
                         ("usage-inline", "unknown option --password"), ("usage-empty", "empty"),
                         ("usage-oversize", "64 KiB"), ("usage-no-tty", "no terminal")]:
        require(code(name) == "2" and needle in text(f"{name}.err") and "manager unavailable" not in text(f"{name}.err"),
                f"{name} is a usage error: {code(name)} {text(f'{name}.err')}")
    require(code("never-created") == "1" and "NOT_FOUND" in text("never-created.err"),
            "empty and oversize values never reached the server")

    # AC3: no canary anywhere: argv, environment, terminals, evidence files.
    canaries = {name: bytes.fromhex(value) for name, value in json.loads(canaries_path.read_text()).items()}
    needles = []
    for name, value in canaries.items():
        trimmed = value.rstrip(b"\n")
        needles += [(name, trimmed), (name, trimmed.hex().encode()), (name, hashlib.sha256(value).hexdigest().encode()),
                    (name, hashlib.sha256(trimmed).hexdigest().encode())]
    for name in ("login-prompt", "set-prompt"):
        record = driven(name)
        require(record.get("ps", {}).get("args") and record.get("ps", {}).get("env"),
                f"{name}: argv and environment were captured while the prompt waited")
    scanned, leaks = 0, []
    for path in sorted(evidence.rglob("*")):
        if not path.is_file() or path.name == "validator.stdout":
            continue
        data = path.read_bytes()
        scanned += 1
        leaks += [f"{name} in {path.relative_to(evidence)}" for name, needle in needles if needle in data]
    require(scanned > 40 and not leaks, f"no canary in any of {scanned} evidence files: {leaks}")
    print(f"W09A3 validation passed: {count} checks")


if __name__ == "__main__":
    main()
