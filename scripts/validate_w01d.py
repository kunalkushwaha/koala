#!/usr/bin/env python3
"""Independent checks over W01D evidence: full-profile executions run in
systemd's namespaces while keeping the control container's mounts."""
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
            raise SystemExit(f"W01D validation failed: {message}")

    def raw(name):
        path = cases / name
        return path.read_bytes() if path.exists() else b""

    def text(name):
        return raw(name).decode(errors="replace")

    def code(name):
        return text(f"{name}.exit").strip()

    def js(name):
        try:
            return json.loads(text(name) or "null") or {}
        except json.JSONDecodeError:
            return {}

    require(code("create") == "0" and code("start") == "0", f"create and start: {text('create.err')} {text('start.err')}")

    # AC1: systemd's namespaces.
    state = text("systemd.out").splitlines()[0] if text("systemd.out") else ""
    require(state in ("running", "degraded"), f"systemctl is-system-running: {text('systemd.out')} {text('systemd.err')}")
    require(code("units") == "0" and text("units.out").split() == ["active", "active"],
            f"docker and containerd active: {text('units.out')} {text('units.err')}")
    require(code("pidns") == "0" and "same-pid-ns" in text("pidns.out"), f"the PID namespace is systemd's: {text('pidns.out')}")
    require(code("journal") == "0", f"journalctl reads the unit journal: {text('journal.err')}")

    # AC2: the mounts, and system processes by PID.
    require(code("volume") == "0" and text("volume.out") == "w01d-42\nsrc-v1\n", f"volume and share: {text('volume.out')}")
    require(code("ro") == "0" and text("ro.out") == "refused\n", f"the RO share refuses a write: {text('ro.out')}")
    require(code("kill-system") == "0" and text("kill-system.out").startswith("signalled-"),
            f"dockerd is signalled by the PID ps shows: {text('kill-system.out')} {text('kill-system.err')}")

    # AC3: exec semantics.
    require(code("binary") == "7" and raw("binary.out") == b"\x00\x01\xff\xfeabc\x1b[2J\n"
            and b"ERR\x00X\n" in raw("binary.err"), f"binary stdout/stderr and exit 7: {raw('binary.out')!r}")
    view = js("binary.result.json")
    require(view.get("reason") == "exited" and view.get("exitCode") == 7, f"the durable result: {view}")
    require(code("stdin") == "0" and raw("stdin.out") == b"HELLO\nWORLD\n", f"stdin: {raw('stdin.out')!r}")
    require(code("identity") == "0" and text("identity.out") == "one /tmp 65534:65534\n",
            f"environment, cwd and numeric user: {text('identity.out')} {text('identity.err')}")
    failed = js("start-failed-inspect.out")
    require(code("start-failed") == "125" and failed.get("exitCode") is None
            and failed.get("reason") == "start_failed" and failed.get("state") == "failed",
            f"a missing program is a start failure, not an exit: {failed} {text('start-failed.err')}")
    require(code("signal") == "143", f"a TERM-killed command exits 128+15: {code('signal')}")

    # AC4: timeout, cancellation, escalation, broker restart.
    require(code("timeout") == "124", f"a timeout exits 124: {code('timeout')}")
    require(code("cancel") == "130" and js("cancel-inspect.out").get("reason") == "cancelled",
            f"Ctrl-C cancels: {code('cancel')} {js('cancel-inspect.out')}")
    escalated = js("escalate-inspect.out")
    require(code("escalate") == "130" and escalated.get("reason") == "cancelled" and escalated.get("signal") == 9,
            f"a TERM-ignoring workload is ended by the USR2 escalation (SIGKILL): {escalated}")
    require(code("escalate-left") == "0" and text("escalate-left.out").strip() == "0",
            f"no cancelled workload process remains: {text('escalate-left.out')}")
    before, after = text("broker-before.out").strip(), text("broker-after.out").strip()
    require(code("broker-restart") == "0" and before.isdigit() and after.isdigit() and before != after,
            f"the broker restarted: {before} -> {after} {text('broker-restart.err')}")
    require("detached" in text("long.err") and code("long-attach") == "3" and "survived" in text("long-attach.out"),
            f"a running execution survives the broker restart: {code('long-attach')} {text('long-attach.out')}")

    # AC5: a PTY with a controlling terminal.
    pty = js("pty.json")
    require(pty.get("steps") == [True, True, True] and pty.get("exit") == 4,
            f"a terminal, Ctrl-C to a foreground sleep (130), exit 4: {pty.get('steps')} {pty.get('exit')}")

    require(code("stop") == "0" and code("rm") == "0" and code("volume-rm") == "0", "stop, rm and volume rm")
    require(js("list-final.out").get("items") == [], "no VM remains")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"W01D validation passed: {count} checks")


if __name__ == "__main__":
    main()
