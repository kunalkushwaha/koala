#!/usr/bin/env python3
"""Independent checks over W07B3A evidence: per-invocation stdout, stderr and
exit status of the real `koala` binary, curl comparison and stand-in logs."""
import json
import sys
from pathlib import Path

CONTROL = [b"\x1b", b"\x9b", "‮".encode(), "\u009b".encode(), b"\x07"]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W07B3A validation failed: {message}")


def main():
    evidence = Path(sys.argv[1])
    cli = evidence / "cli"
    checks = Checks()

    def out(name):
        return (cli / f"{name}.out").read_bytes()

    def err(name):
        return (cli / f"{name}.err").read_bytes()

    def code(name):
        return int((cli / f"{name}.exit").read_text())

    def single_json(name):
        text = out(name).decode()
        value = json.loads(text)
        checks.require(text.count("\n") == 1, f"{name}: exactly one JSON value on stdout")
        return value

    # Human create: receipt on stderr at once, result on stdout.
    checks.require(code("create") == 0 and err("create").startswith(b"accepted operation ")
                   and out("create").startswith(b"succeeded "), "create --wait")
    created = single_json("create-json")
    checks.require(code("create-json") == 0 and created["state"] == "succeeded" and err("create-json") == b"",
                   "--json create: one value, quiet stderr")
    listing = single_json("list-json")
    curl = json.loads((evidence / "api" / "curl-list.json").read_text())
    checks.require(listing["items"] == curl["items"], "the CLI list equals the raw API list")
    checks.require(b"dev-box" in out("list") and b"twin" in out("list"), "human list")
    checks.require(code("start") == 0, "start by name --wait")
    detail = single_json("inspect-json")
    checks.require(detail["observedState"] == "Running" and detail["name"] == "dev-box", "inspect by name")
    again = single_json("start-again")
    checks.require(again["state"] == "succeeded", "start of a running VM completes at once")
    stopped = single_json("stop")
    checks.require(stopped["state"] == "succeeded" and stopped["result"]["state"] == "Stopped", "stop --wait")

    # Ambiguity is refused with the IDs; an ID still resolves exactly.
    checks.require(code("create-dup") == 1 and b"409 CONFLICT" in err("create-dup")
                   and b"/name" in err("create-dup") and out("create-dup") == b"",
                   "a duplicate live name is refused at once")
    checks.require(code("ambiguous") == 1 and b"AMBIGUOUS_NAME" in err("ambiguous")
                   and b"11111111-1111-4111-8111-111111111111" in err("ambiguous")
                   and b"33333333-3333-4333-8333-333333333333" in err("ambiguous"),
                   "ambiguous names are refused with the IDs")
    checks.require(single_json("by-id")["id"] == detail["id"], "exact ID wins")

    # Ctrl-C ends only the local wait; the remote operation completes.
    checks.require(code("interrupted") == 130 and b"continues" in err("interrupted"), "SIGINT exit 130")
    remote = json.loads((evidence / "api" / "interrupted-op.json").read_text())
    checks.require(remote["state"] == "succeeded", f"the remote start completed {remote['state']}")
    checks.require(code("stop-after-interrupt") == 0 and code("rm") == 0 and code("rm-twin") == 0,
                   "cleanup through the CLI")
    checks.require(code("usage") == 2 and b"usage:" in err("usage"), "usage errors exit 2")
    checks.require(code("untrusted") == 1 and b"refusing the manager socket" in err("untrusted"),
                   "a non-socket path is refused")
    checks.require(code("no-manager") == 1 and b"manager unavailable" in err("no-manager"),
                   "an absent manager is reported")

    # Lost receipt: retried with the same key, once accepted.
    def posts(mode):
        lines = [json.loads(l) for l in (evidence / f"fake-{mode}.log").read_text().splitlines()]
        return [l for l in lines if l["method"] == "POST"]
    once = posts("lost-once")
    checks.require(len(once) == 2 and once[0]["key"] and once[0]["key"] == once[1]["key"]
                   and code("fake-lost-once") == 0, f"one key across the retry {once}")
    always = posts("lost-always")
    checks.require(len(always) == 3 and len({p["key"] for p in always}) == 1
                   and code("fake-lost-always") == 3 and always[0]["key"].encode() in err("fake-lost-always")
                   and b"koala inspect" in err("fake-lost-always"),
                   "unknown outcome: three attempts, one key, exit 3 with the key")

    # Hostile text never reaches the terminal raw.
    for name in ["hostile-list", "hostile-error"]:
        for stream in (out(name), err(name)):
            checks.require(not any(c in stream for c in CONTROL), f"{name}: no raw control bytes")
    checks.require(b"\\u{1b}" in out("hostile-list") and b"\\u{202e}" in out("hostile-list"),
                   "controls are shown escaped")
    checks.require(b"\\u{1b}" in err("hostile-error") and code("hostile-error") == 1, "hostile error escaped")
    print(f"W07B3A validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
