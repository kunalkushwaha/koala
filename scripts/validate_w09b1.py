#!/usr/bin/env python3
"""Independent checks over W09B1 evidence: the disposable CI journey, the
exit matrix, manager and worker loss mid-job, and cleanup ordering."""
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
            raise SystemExit(f"W09B1 validation failed: {message}")

    def raw(name):
        path = cases / name
        return path.read_bytes() if path.exists() else b""

    def text(name):
        return raw(name).decode(errors="replace")

    def code(name):
        return text(f"{name}.exit").strip()

    def js(name):
        return json.loads(raw(name) or b"{}")

    events = [json.loads(line) for line in text("events.out").splitlines() if line.startswith("{")]

    def ordered(vm):
        """Kinds of a VM's events in sequence order."""
        mine = sorted((e for e in events if e.get("vmId") == vm), key=lambda e: e.get("sequence", 0))
        return [e.get("kind") for e in mine]

    def cleaned_after_stop(vm):
        """The disposable VM's cleanup completed after its stop was recorded."""
        kinds = ordered(vm)
        if "cleanup.completed" not in kinds:
            return False, kinds
        cleaned = kinds.index("cleanup.completed")
        stopped = [i for i, k in enumerate(kinds) if k in ("vm.stopped", "vm.failed")]
        return bool(stopped) and stopped[0] < cleaned, kinds

    # AC1: the CI journey.
    receipt = js("ci-run.out")
    require(code("ci-run") == "0" and receipt.get("vmId") and receipt.get("executionId"), f"the detached run: {receipt}")
    require(code("ci-copy-in") == "0" and code("ci-copy-out") == "0" and code("ci-done") == "0",
            f"copies in and out: {text('ci-copy-in.err')} {text('ci-copy-out.err')} {text('ci-done.err')}")
    host = sorted(l.split()[0] + " " + l.split()[1] for l in text("host-inputs.sha256").splitlines() if l.strip())
    guest = sorted(l.split()[0] + " " + l.split()[1] for l in text("guest-inputs.sha256").splitlines() if l.strip())
    require(len(host) == 3 and host == guest, f"the guest built from exactly the copied inputs: {host} vs {guest}")
    require(text("artifact-copied.sha256").strip() == text("artifact-expected.sha256").strip() != "",
            "the copied-out artifact matches its inputs")
    require(code("ci-attach") == "0" and raw("ci-attach.out") == b"BIN\x00\x01\xff\xfe\x1b[2Jend\n",
            f"attach replays the build's exact stdout and exits 0: {raw('ci-attach.out')!r}")
    require(b"build-log line\n" in raw("ci-attach.err"), "stderr carries the build log")
    result = js("ci-attach.result.json")
    require(result.get("reason") == "exited" and result.get("exitCode") == 0, f"durable result: {result}")
    ok, kinds = cleaned_after_stop(text("ci-vm").strip())
    require(text("ci-gone").strip() == "yes" and ok, f"the CI VM was cleaned after its stop and is gone: {kinds}")

    # AC2: the exit matrix.
    require(code("exit7") == "7" and raw("exit7.out") == b"seven\n", f"exit 7: {code('exit7')}")
    require(code("signal") == "143", f"TERM gives 143: {code('signal')}")
    require(code("timeout") == "124", f"a timeout gives 124: {code('timeout')}")
    require(code("ctrlc") == "130" and text("ctrlc.err").count("cancelling execution") == 1,
            f"Ctrl-C gives 130 and cancels once: {code('ctrlc')} {text('ctrlc.err')}")

    # AC3: manager and worker loss mid-job.
    mgr = js("mgr-run.out")
    view = js("mgr-inspect.out")
    require(code("mgr-attach") == "4" and view.get("executionId", view.get("id")) == mgr.get("executionId")
            and view.get("reason") == "exited" and view.get("exitCode") == 4,
            f"across a manager SIGKILL the execution keeps its ID and result: {code('mgr-attach')} {view}")
    require(b"tick-30" in raw("mgr-attach.out"), "the workload's output survived the restart")
    ok, kinds = cleaned_after_stop(text("mgr-vm").strip())
    require(text("mgr-gone").strip() == "yes" and ok, f"the job VM was deleted after its stop: {kinds}")
    require(text("wk-worker.txt").strip() not in ("", "none"), "the job's worker was found and killed")
    lost = js("wk-inspect.out")
    require(code("wk-attach") == "125" and lost.get("reason") == "lost",
            f"a worker SIGKILL yields lost (125): {code('wk-attach')} {lost}")
    ok, kinds = cleaned_after_stop(text("wk-vm").strip())
    require(text("wk-gone").strip() == "yes" and ok, f"the lost job's VM was still cleaned after a confirmed stop: {kinds}")
    listed = json.loads(raw("list-final.out") or b"{}")
    items = listed.get("items", listed) if isinstance(listed, dict) else listed
    require(items == [], f"no VM remains: {text('list-final.out')[:200]}")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"W09B1 validation passed: {count} checks")


if __name__ == "__main__":
    main()
