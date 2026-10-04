#!/usr/bin/env python3
"""Independent checks over W08B1 evidence: the logs API on a real full guest
(follow, resume, pages, quota, stall, typed errors, escaped CLI output)."""
import base64
import json
import sys
from pathlib import Path

EXPECTED = b"".join(b"line %d \x1b[31mred\x1b[0m\n" % i for i in range(300))


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W08B1 validation failed: {message}")


def lines(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]


def data(objects, channel="stdout"):
    return b"".join(base64.b64decode(o["data"]) for o in objects
                    if "data" in o and o.get("channel") == channel)


def escape(text):
    """The CLI's rendering: newlines and tabs kept, other controls escaped."""
    out = []
    for ch in text:
        v = ord(ch)
        if ch in "\n\t":
            out.append(ch)
        elif v < 0x20 or v == 0x7F or 0x80 <= v <= 0x9F or v in (
                0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                0x2066, 0x2067, 0x2068, 0x2069, 0xFFFD):
            out.append("\\u{%x}" % v)
        else:
            out.append(ch)
    return "".join(out)


def main():
    evidence = Path(sys.argv[1])
    api, cli = evidence / "api", evidence / "cli"
    checks = Checks()

    def body(name): return json.loads((api / f"{name}.json").read_text())
    def status(name): return int((api / f"{name}.status").read_text())

    checks.require(body("writer-result")["state"] == "completed", "the writer exec completed")

    # Follow while the guest wrote: every byte once, then an explicit end.
    followed = lines(evidence / "follow.ndjson")
    checks.require(data(followed) == EXPECTED, f"follow is byte-exact ({len(data(followed))} bytes)")
    checks.require(followed[-1].get("type") == "end" and followed[-1]["reason"] == "complete",
                   "follow ends with reason complete")
    checks.require(all(o.get("v") == 1 and "cursor" in o for o in followed), "every line is versioned with a cursor")
    checks.require(not any("gap" in o for o in followed), "no gap in a fully retained stream")

    # A follower cut after 2 s resumes from its last cursor with no loss or repeat.
    cut, resumed = lines(evidence / "follow-cut.ndjson"), lines(evidence / "follow-resumed.ndjson")
    checks.require(0 < len(data(cut)) < len(EXPECTED), f"the cut follower got a prefix ({len(data(cut))})")
    checks.require(data(cut) + data(resumed) == EXPECTED, "cut + resumed is exactly the output")
    checks.require(resumed[-1].get("type") == "end", "the resumed follower ends explicitly")

    # Pages after completion.
    pages = json.loads((evidence / "pages.json").read_text())
    checks.require(all(p["status"] == 200 for p in pages) and len(pages) > 3, f"{len(pages)} pages")
    paged = b"".join(data(p["page"]["entries"]) for p in pages)
    checks.require(paged == EXPECTED, "pages reassemble the output exactly")
    checks.require(pages[-1]["page"]["complete"] is True, "the last page is complete")
    for p in pages:
        raw = json.dumps(p["page"]).encode()
        checks.require(b"\x1b" not in raw, "JSON carries guest bytes only as base64")

    # The CLI: escaped on a pipe and on a terminal; JSON passes through.
    rendered = escape(EXPECTED.decode())
    checks.require((cli / "logs-pipe.out").read_text() == rendered, "pipe output is the escaped rendering")
    checks.require((cli / "follow-pipe.out").read_text() == rendered, "follow pipe output is the escaped rendering")
    tty = (cli / "logs-tty.raw").read_bytes()
    checks.require(b"\x1b[31m" not in tty and b"line 299 \\u{1b}[31mred" in tty,
                   "the terminal never receives the guest's escape sequences")
    json_pages = [json.loads(l) for l in (cli / "logs-json.out").read_text().splitlines() if l.strip()]
    checks.require(b"".join(data(p["entries"]) for p in json_pages) == EXPECTED, "--json pages carry the bytes")
    checks.require(int((cli / "logs-serial.exit").read_text()) == 0
                   and len((cli / "logs-serial.out").read_text()) > 1_000, "serial logs render")
    checks.require("\x1b" not in (cli / "logs-serial.out").read_text(), "serial output escaped")

    # Typed errors.
    checks.require(status("err-stale") == 409 and body("err-stale")["error"]["code"] == "STALE_RUN", "stale run 409")
    checks.require(status("err-cursor") == 400 and body("err-cursor")["error"]["code"] == "INVALID_CURSOR",
                   "bad cursor 400")
    checks.require(status("err-args") == 400, "a missing source is 400")

    # Quota: 8 followers per user, the 9th refused, released on close.
    quota = json.loads((evidence / "quota.json").read_text())
    checks.require(quota["statuses"] == [200] * 8 + [429], f"quota {quota['statuses']}")
    checks.require(quota["afterRelease"] == 200, "closed followers release the quota")

    # Stall: the API kept answering; the stalled connection was closed.
    stall = json.loads((evidence / "stall.json").read_text())
    checks.require(stall["closed"], "the stalled follower was closed by the write deadline")
    checks.require(max(stall["probeSeconds"]) < 2.0 and len(stall["probeSeconds"]) >= 10,
                   f"the API stayed responsive during the stall (max {max(stall['probeSeconds']):.3f}s)")
    checks.require(stall["receivedAfterStall"] < 8 << 20, "the stalled reader held a bounded amount")
    checks.require((evidence / "workers-final.txt").read_text().strip() == "", "no worker remains")
    print(f"W08B1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
