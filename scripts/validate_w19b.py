#!/usr/bin/env python3
"""W19B: validate an evidence directory from scripts/test-w19b.sh.

One PASS or FAIL line per check, then a RESULT line. Exit 0 only if all pass.
"""
import json
import re
import sqlite3
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
cli = evidence / "cli"
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))


def text(name):
    return "".join((cli / f"{name}.{part}").read_text() if (cli / f"{name}.{part}").exists() else ""
                   for part in ("out", "err"))


def code(name):
    path = cli / f"{name}.exit"
    return int(path.read_text().strip()) if path.exists() else None


def works(name):
    check(f"{name}: works", code(name) == 0, f"exit {code(name)}: {text(name).strip()[-200:]}")


def refused(name, why):
    """A failure counts only from a running VM that ran the command."""
    status, output = code(name), text(name)
    ran = "NOT_FOUND" not in output and "is not running" not in output and "execution " in output
    check(f"{name}: refused ({why})", status not in (0, None) and ran, f"exit {status}: {output.strip()[-200:]}")


# Help and usage errors.
help_text = " ".join(" ".join(l.split()) for l in text("help").splitlines())
check("help: lists --domain", "--domain NAME[:PORTS] With --no-internet: reach this host" in help_text
      and "over TLS" in help_text)
check("help: within 80 columns", all(len(l) <= 80 for l in text("help").splitlines()))
for name, message in [
    ("refuse-internet", "--domain needs --no-internet: a domain grant lets a VM without the internet reach a host"),
    ("refuse-name", "--domain takes NAME[:PORT[,PORT...]], a host name such as pypi.org or *.example.com"),
    ("refuse-run", "--domain, --secret-env and --secret-file apply to create"),
]:
    check(f"{name}: refused with its message", code(name) not in (0, None) and message in text(name),
          text(name).strip()[:200])

# W19B F1: a public suffix is refused at create, before anything exists.
check("refuse-suffix: --domain *.co.uk is refused in one line",
      code("refuse-suffix") not in (0, None) and "--domain *.co.uk is a public suffix; grant a host under it" in text("refuse-suffix")
      # one refusal line, then the CLI's usual "Run 'koala … --help'" hint for any usage error
      and len([l for l in text("refuse-suffix").strip().splitlines() if not l.startswith("Run 'koala")]) == 1,
      text("refuse-suffix").strip()[:300])
check("refuse-suffix-below: --domain *.amazonaws.com is refused (it covers s3.amazonaws.com)",
      code("refuse-suffix-below") not in (0, None) and "covers a public suffix" in text("refuse-suffix-below"),
      text("refuse-suffix-below").strip()[:300])
check("refuse-spec-suffix: a VM definition with *.github.io is refused",
      code("refuse-spec-suffix") not in (0, None) and "can't be or cover a public suffix" in text("refuse-spec-suffix"),
      text("refuse-spec-suffix").strip()[:300])
check("nothing was created for the refused suffix grants",
      '"badsuffix"' not in text("list-after-suffix") and '"name" : "x"' not in text("list-after-suffix")
      and '"name":"x"' not in text("list-after-suffix"), text("list-after-suffix")[:300])

# The VM, its plan and inspect.
host = (evidence / "granted-address.txt").read_text().strip()
check("create-dom: created", code("create-dom") == 0, text("create-dom")[-300:])
check("start-dom: started", code("start-dom") == 0, text("start-dom")[-300:])
plan = text("create-dom").splitlines()
check("create-dom: the plan shows internet off and the grant",
      any(l.strip() == "internet off" for l in plan) and any(l.strip() == "domain example.com:80,443/tcp" for l in plan),
      [l for l in plan if "internet" in l or "domain" in l])
check("inspect-dom: shows the grant", "domain example.com:80,443/tcp" in text("inspect-dom"))
try:
    spec = json.loads((cli / "inspect-dom-json.out").read_text())
    blob = json.dumps(spec)
    check("inspect-dom --json: the domain grant in the spec",
          '"kind": "domain"' in blob and '"name": "example.com"' in blob and '"internet": false' in blob)
except (OSError, ValueError) as error:
    check("inspect-dom --json: the domain grant in the spec", False, str(error))
check("refuse-spec: a domain grant with the internet on is refused",
      code("refuse-spec") not in (0, None) and "A domain grant needs" in text("refuse-spec"),
      text("refuse-spec").strip()[:300])

# Probes in the VM with the grant.
works("dns-granted")
check("dns-granted: an address was found", re.fullmatch(r"\d+\.\d+\.\d+\.\d+", host) is not None, host)
refused("dns-other", "a name not granted")
refused("http-granted", "plain HTTP: domain grants are TLS only")
works("https-granted")
refused("http-other", "a name not granted")
refused("http-wrong-host", "a Host that isn't granted")
refused("http-address", "plain HTTP to the bare address")
refused("https-address-busybox", "HTTPS to the bare address")
refused("https-no-sni", "TLS with no server name")
refused("https-sni-other", "a server name not granted, at a granted address")
refused("https-granted-port80", "TLS on port 80, where example.com doesn't speak TLS")
works("https-granted-again")

# The control VM.
check("create-ctl: created", code("create-ctl") == 0)
check("start-ctl: started", code("start-ctl") == 0)
refused("ctl-dns", "no grant")
refused("ctl-https", "no grant")
refused("ctl-https-address", "no grant")

# The audit ledger: domain reasons are recorded, names never.
try:
    database = sqlite3.connect(evidence / "state-after.sqlite3")
    rows = [dict(zip([c[0] for c in cursor.description], row)) for cursor in
            [database.execute("SELECT * FROM audit_events")] for row in cursor.fetchall()]
    blob = json.dumps(rows, default=str)
    transitions = {str(r.get("transition", "")) for r in rows}
    found = sorted(t for t in transitions if ".domain-" in t)
    check("audit: domain refusals are classified", any(t.startswith("tcp.80.domain-") for t in found)
          and any(t.startswith("tcp.443.domain-") for t in found), found)
    check("audit: no unclassified refusal", not any(t.endswith(".unclassified") for t in transitions),
          sorted(t for t in transitions if t.endswith(".unclassified")))
    check("audit: no guest-chosen name or address is kept",
          "example.net" not in blob and "example.com" not in blob and (not host or host not in blob))
except Exception as error:  # noqa: BLE001 - reported as a failed check
    check("audit: readable", False, str(error))

# The soak.
soak = text("soak")
match = re.search(r"ok=(\d+) fail=(\d+)", soak)
ok_count, fail_count = (int(match.group(1)), int(match.group(2))) if match else (0, -1)
samples = [line.split() for line in (evidence / "soak/samples.txt").read_text().splitlines()] \
    if (evidence / "soak/samples.txt").exists() else []
host_failures = sum(1 for s in samples if len(s) == 3 and not s[2].startswith(("2", "3")))
check("soak: the fetches ran", match is not None and ok_count > 0, soak[-200:])
check("soak: every failure is matched by the Mac's own reach failing, or under 1%",
      match is not None and (fail_count == 0 or fail_count <= max(host_failures, ok_count // 100)),
      f"ok {ok_count} fail {fail_count}, host failures {host_failures}")
rss = [int(s[1]) for s in samples if len(s) == 3 and s[1].isdigit()]
check("soak: the helper's memory stays bounded",
      len(rss) >= 2 and rss[-1] <= rss[0] * 1.5 + 10240, f"RSS KiB samples {rss}")

strays = (evidence / "strays-after.txt").read_text() if (evidence / "strays-after.txt").exists() else ""
check("no worker of this run is left", "koala-w19b-" not in strays, strays[:200])

passed = sum(results)
print(f"RESULT: {'PASS' if passed == len(results) else 'FAIL'} ({passed}/{len(results)})")
sys.exit(0 if passed == len(results) else 1)
