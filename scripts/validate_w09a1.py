#!/usr/bin/env python3
"""Independent checks over W09A1 evidence: run/exec/attach on a real guest
(byte-exact channels, exit mapping, Ctrl-C, PTY detach/reattach, a manager
restart mid-stream, result files, a disposable job)."""
import json
import re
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
            raise SystemExit(f"W09A1 validation failed: {message}")

    def raw(name):
        path = cases / name
        return path.read_bytes() if path.exists() else b""

    def code(name):
        return raw(f"{name}.exit").decode().strip()

    def result(name):
        return json.loads(raw(f"{name}.result.json") or b"{}")

    def inspect(name):
        return json.loads(raw(f"{name}.out") or b"{}")

    # AC2: byte-exact channels. stdout is the workload's alone; stderr carries
    # the workload bytes unchanged beside the CLI's own lines.
    require(code("binary") == "7", f"exit follows the guest's exit 7: {code('binary')}")
    require(raw("binary.out") == b"\x00\x01\xff\xfeabc\x1b[2J\n", f"stdout bytes exact: {raw('binary.out')!r}")
    require(b"ERR\x00X\n" in raw("binary.err"), f"stderr bytes exact: {raw('binary.err')!r}")
    require(b"\x00\x01\xff\xfe" not in raw("binary.err") and b"ERR\x00" not in raw("binary.out"), "channels never cross")
    view = result("binary")
    require(view.get("reason") == "exited" and view.get("exitCode") == 7 and view.get("state") == "completed",
            f"the result file holds the terminal execution: {view}")
    require(raw("binary.result.mode").decode().strip() == "600", "the result file is mode 0600")
    require(code("stdin") == "0" and raw("stdin.out") == b"HELLO\nWORLD\n", f"stdin reaches the guest: {raw('stdin.out')!r}")
    require(code("signal") == "143", f"a TERM-killed command exits 128+15: {code('signal')}")
    require(code("timeout") == "124", f"a host-managed timeout exits 124: {code('timeout')}")
    require(code("json-refused") == "2" and raw("json-refused.out") == b"", "--json without a result file is a usage error")

    # AC2: Ctrl-C cancels once and the durable result is observed.
    require(code("cancel") == "130", f"Ctrl-C ends with 130: {code('cancel')}")
    err = raw("cancel.err").decode(errors="replace")
    require(err.count("cancelling execution") == 1, f"exactly one cancel was requested: {err}")
    cancelled = inspect("cancel-inspect")
    require(cancelled.get("reason") == "cancelled" and cancelled.get("state") in ("completed", "failed"),
            f"the execution is durably cancelled: {cancelled}")

    # AC2: PTY raw bytes, detach by escape, reattach, exit.
    detach = json.loads(raw("pty-detach.json") or b"{}")
    require(detach.get("exit") == 0 and all(step.get("ok", True) for step in detach.get("steps", [])),
            f"the PTY session saw every expected byte sequence and detached: {detach.get('steps')}")
    require("\x1b[31mred\x1b[0m" in detach.get("output", ""), "ANSI bytes pass through the raw PTY unchanged")
    reattach = json.loads(raw("pty-reattach.json") or b"{}")
    require(reattach.get("exit") == 5 and all(step.get("ok", True) for step in reattach.get("steps", [])),
            f"reattach continued the same shell and mapped exit 5: {reattach.get('steps')} exit={reattach.get('exit')}")
    pty_view = inspect("pty-inspect")
    require(pty_view.get("reason") == "exited" and pty_view.get("exitCode") == 5, f"durable PTY result: {pty_view}")

    # AC1: a manager restart mid-stream; one remote action, complete output.
    require(code("stream") == "0", f"the streamed command finished with 0 after the restart: {code('stream')}")
    lines = raw("stream.out").decode().split("\n")
    expected = [f"line-{i}" for i in range(1, 25)] + ["done", ""]
    require(lines == expected, f"output is complete, ordered and never duplicated: {lines}")
    require(b"reattaching" in raw("stream.err"), "the client reattached after the loss")
    require(result("stream").get("exitCode") == 0, "the stream's result file is the durable result")

    # AC1: a disposable job, attached and detached.
    require(code("run") == "3" and raw("run.out") == b"job-ok\n", f"run maps the job exit: {code('run')} {raw('run.out')!r}")
    require(result("run").get("reason") == "exited", "run writes the result file")
    detached = json.loads(raw("run-detach.out") or b"{}")
    require(code("run-detach") == "0" and detached.get("executionId") and detached.get("vmId"),
            f"--detach prints the receipt as JSON: {detached}")
    require(code("run-attach") == "0" and b"later" in raw("run-attach.out"), f"attach to the detached job: {raw('run-attach.out')!r}")
    require(inspect("run-inspect").get("reason") == "exited", "the detached job completed")
    require(raw("workers-final.txt") == b"" or raw("workers-final.txt").split() == [], "no worker remains")
    print(f"W09A1 validation passed: {count} checks")


if __name__ == "__main__":
    main()
