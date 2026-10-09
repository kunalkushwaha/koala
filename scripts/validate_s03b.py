#!/usr/bin/env python3
"""S03B validator.

  CANARY_FILE=... validate_s03b.py scan EVIDENCE ROOTS RT PS_FILE CRASH_LIST > canary-scan.json
  validate_s03b.py check EVIDENCE

`scan` runs while the canary still exists: it reads every evidence file, the
run's state and runtime roots (VM disk images, consoles, logs, spools), host
`ps` output and new crash reports for the raw/base64/hex canary, and checks the
upstream capture holds it only as Authorization. It writes names and counts,
never values. `check` asserts AC1-AC4 from the evidence alone."""
import base64
import glob
import json
import os
import re
import sys

mode, E = sys.argv[1], sys.argv[2]


def scan():
    roots, rt, ps_file, crash_list = sys.argv[3:7]
    canary = open(os.environ["CANARY_FILE"]).read().strip().encode()
    forms = {"raw": canary, "base64": base64.b64encode(canary), "hex": canary.hex().encode()}
    overlap = max(len(f) for f in forms.values())
    hits, files, total, largest = [], 0, 0, 0
    capture_name = os.path.join(E, "broker", "upstream-capture.jsonl")

    def scan_file(path, label):
        nonlocal files, total, largest
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as handle:
                tail = b""
                while True:
                    chunk = handle.read(8 << 20)
                    if not chunk:
                        break
                    window = tail + chunk
                    for name, needle in forms.items():
                        if needle in window:
                            hits.append({"file": label, "form": name})
                    tail = window[-overlap:]
        except OSError:
            return
        files += 1
        total += size
        largest = max(largest, size)

    for base in (E, roots, rt):
        for directory, _, names in os.walk(base):
            for name in names:
                path = os.path.join(directory, name)
                if path.startswith(capture_name) or os.path.islink(path):
                    continue
                scan_file(path, os.path.relpath(path, os.path.dirname(base)))
    scan_file(ps_file, "host-ps-arguments")
    crash = [line.strip() for line in open(crash_list) if line.strip()]
    for path in crash:
        scan_file(path, "crash:" + os.path.basename(path))
    hits = [dict(t) for t in {tuple(sorted(h.items())) for h in hits}]
    # The upstream leg: the credential appears only as the Authorization value.
    requests, stray, auth_ok = 0, [], True
    for line in open(capture_name, "rb"):
        record = json.loads(line)
        if record.get("event") == "request":
            requests += 1
            auth_ok &= record["authorization"].encode() == b"Bearer " + canary
        rest = json.dumps({k: v for k, v in record.items() if k != "authorization"}).encode()
        if any(f in rest for f in forms.values()):
            stray.append(record.get("event"))
    pcap = open(os.path.join(E, "guest", "agent-eth0.pcap"), "rb").read() if os.path.exists(
        os.path.join(E, "guest", "agent-eth0.pcap")) else b""
    json.dump({"scannedFiles": files, "scannedBytes": total, "largestFile": largest, "crashReports": len(crash),
               "hits": hits, "upstreamRequests": requests, "upstreamAuthorizationIsCredential": auth_ok,
               "upstreamStray": stray, "pcapBytes": len(pcap),
               "pcapHasInvoke": b"POST /v1/invoke" in pcap, "pcapHasResult": b"echo:summarize s03b" in pcap,
               "pcapHasCanary": any(f in pcap for f in forms.values())}, sys.stdout, indent=1)


if mode == "scan":
    scan()
    sys.exit(0)

checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def guest(name):
    """Probe output: status/ms and JSON body, or connect/io failure."""
    text = read("guest", f"{name}.out")
    out = {"raw": text[:300]}
    m = re.search(r"^status=(\d+) ms=(\d+)\n([^\n]*)", text, re.M)  # the body is one JSON line
    if m:
        out.update(status=int(m.group(1)), ms=int(m.group(2)))
        try:
            out["json"] = json.loads(m.group(3).strip())
        except ValueError:
            out["json"] = None
    else:
        m = re.search(r"^(connect|io)=([^\n]*?) (?:bytes=\d+ )?ms=(\d+)", text, re.M)
        if m:
            out.update(failure=m.group(1), reason=m.group(2), ms=int(m.group(3)))
    return out


def host(name):
    try:
        return json.loads(read("cases", f"host-{name}.json"))
    except ValueError:
        return {}


def code(res):
    return ((res.get("json") or res.get("broker") or {}).get("error") or {}).get("code")


def host_status(res):
    m = re.match(r"status=(\d+)", res.get("brokerLine") or "")
    return int(m.group(1)) if m else None


def denied(res):
    return "status" not in res and res.get("failure") in ("connect", "io")


scan_result = json.loads(read("canary-scan.json") or "{}")
agent_spec = json.loads(read("cases", "agent.json"))["spec"]
other_spec = json.loads(read("cases", "other.json"))["spec"]
ports = dict(re.findall(r"(\w+)=(\d+)", read("ports.txt")))

# --- AC1: the allowed operation with no secret, no share, internet off --------
for name, spec, port in [("agent", agent_spec, ports.get("PA")), ("other", other_spec, ports.get("PB"))]:
    net = spec["network"]
    check(spec["secrets"] == [] and spec["shares"] == [] and spec["volumes"] == [] and net["internet"] is False
          and net["allow"] == [{"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [int(port)]}],
          f"AC1 {name}: secrets [], no shares, internet off, one grant to its own endpoint")
for name in ("start-agent", "start-other"):
    check(read("cases", f"{name}.exit").strip() == "0", f"AC1 {name} succeeded", read("cases", f"{name}.err")[:200])
hc = host("complete")
check(hc.get("httpStatus") == 200 and host_status(hc) == 200
      and (hc.get("broker") or {}).get("result", {}).get("output") == "echo:summarize s03b",
      "AC1 host task -> agent -> broker completes an allowed upstream operation", str(hc)[:300])
hn = host("count")
check(host_status(hn) == 200 and (hn.get("broker") or {}).get("result") == {"count": 3}, "AC1 host count task works", str(hn)[:200])
dc = guest("direct-complete")
check(dc.get("status") == 200 and dc["json"]["result"]["output"] == "echo:direct from agent",
      "AC1 the agent calls its broker endpoint directly", dc["raw"])
for vm in ("agent", "other"):
    check("no-run-secrets" in read("guest", f"secrets-{vm}.out"), f"AC1 {vm} has no /run/secrets")
    mounts = read("guest", f"mounts-{vm}.out")
    check(mounts and "virtiofs" not in mounts, f"AC1 {vm} has no host share mounted", mounts[:200])
check(read("guest", "agent-wget-internet.out").strip() == "denied" and denied(guest("agent-to-internet")),
      "AC1 the internet stays off (wget and raw TCP)")

# --- AC2: the credential only on the upstream leg ----------------------------
check(scan_result.get("hits") == [], "AC2 canary (raw/base64/hex) found in no scanned file",
      str(scan_result.get("hits"))[:300])
check(scan_result.get("scannedFiles", 0) >= 100 and scan_result.get("largestFile", 0) >= 64 << 20,
      "AC2 the scan covered evidence, state, VM disk images and logs",
      f"files={scan_result.get('scannedFiles')} bytes={scan_result.get('scannedBytes')} largest={scan_result.get('largestFile')}")
check(scan_result.get("upstreamRequests", 0) >= 10 and scan_result.get("upstreamAuthorizationIsCredential")
      and scan_result.get("upstreamStray") == [],
      "AC2 every upstream request carries the credential, only as Authorization (upstream leg)",
      f"requests={scan_result.get('upstreamRequests')} stray={scan_result.get('upstreamStray')}")
check(scan_result.get("pcapBytes", 0) > 10_000 and scan_result.get("pcapHasInvoke") and scan_result.get("pcapHasResult")
      and not scan_result.get("pcapHasCanary"),
      "AC2 the agent NIC capture holds the broker exchanges (positive control) and no canary",
      f"pcap={scan_result.get('pcapBytes')} invoke={scan_result.get('pcapHasInvoke')} result={scan_result.get('pcapHasResult')}")
check("koala-broker-example" in read("broker", "ps-env.txt"), "AC2 broker argv/environment were captured for the scan")
check(read("crash-reports.txt").strip() == "", "AC2 no Koala or broker crash reports during the run", read("crash-reports.txt")[:200])
hr = host("reflect")
check(host_status(hr) == 502 and code(hr) == "credential_reflected",
      "AC2 a reflecting upstream returns nothing to the guest or host client", str(hr)[:200])

# --- AC3: spoofing, cross-endpoint, arbitrary input, upstream abuse, quotas, revocation
for name in ("forged-vmid", "forged-runid", "forged-endpoint", "arbitrary-url"):
    g = guest(name)
    check(g.get("status") == 400 and code(g) == "unknown_field", f"AC3 {name} refused 400 unknown_field", g["raw"])
g = guest("admin-path")
check(g.get("status") == 404, "AC3 arbitrary path refused 404", g["raw"])
expect = {"redirect": (502, "upstream_redirect"), "reflect": (502, "credential_reflected"),
          "reflect-b64": (502, "credential_reflected"), "oversize": (502, "upstream_too_large"),
          "malformed": (502, "upstream_malformed"), "delay": (504, "upstream_timeout")}
for fixture, (status, error) in expect.items():
    g = guest(f"fixture-{fixture}")
    check(g.get("status") == status and code(g) == error, f"AC3 guest fixture:{fixture} -> {status} {error}", g["raw"])
check(7500 <= guest("fixture-delay").get("ms", 0) <= 9500, "AC3 the deadline holds through the VM path (about 8 s)")
g = guest("fixture-reflect-header")
check(g.get("status") == 200 and g["json"]["result"]["output"] == "header only", "AC3 header reflection stripped", g["raw"])
g = guest("other-complete")
check(g.get("status") == 403 and code(g) == "operation_not_allowed", "AC3 other cannot use the agent's operation", g["raw"])
rates = [guest(f"other-rate-{i}") for i in range(1, 5)]
check([r.get("status") for r in rates] == [200, 200, 200, 429] and code(rates[3]) == "rate_limited",
      "AC3 other's rate limit applies through the VM path", str([(r.get("status"), code(r)) for r in rates]))
for name in ("agent-to-other-endpoint", "other-to-agent-endpoint", "agent-to-decoy", "agent-to-gateway",
             "other-to-agent-8080", "other-to-agent-9090"):
    g = guest(name)
    check(denied(g), f"AC3/AC4 {name} is unreachable", g["raw"])
check(read("decoy.log").strip() == "", "AC3 no connection ever reached the ungranted decoy host service")
audit = [json.loads(line) for line in read("broker", "audit.jsonl").splitlines() if line.strip()]
other_requests = [x for x in audit if x["endpoint"] == "vm-other" and x["outcome"] != "endpoint_revoked"]
check(len(other_requests) == 6, "AC3 the vm-other endpoint served only other's 6 requests (no cross-endpoint use)",
      f"{len(other_requests)}")
check({x["vm"] for x in audit} <= {"agent", "other"} and all(x["vm"] == x["endpoint"][3:] for x in audit),
      "AC3 identity in every audit record comes from the endpoint")
rv = guest("revoke-inflight")
check(rv.get("status") == 503 and code(rv) == "revoked", "AC3 an in-flight guest call ends 503 revoked", rv["raw"])
rev = [x for x in audit if x["outcome"] == "endpoint_revoked" and x["endpoint"] == "vm-agent" and x["reason"] == "removed"]
check(len(rev) == 1 and rev[0]["cancelledUpstream"] == 1, "AC3 revocation cancelled the agent's upstream call", str(rev))
check(denied(guest("after-revoke")) and host_status(host("after-revoke")) is None,
      "AC3 after revocation the agent's endpoint is unreachable (guest and host task)",
      guest("after-revoke")["raw"] + str(host("after-revoke"))[:200])
check(host_status(host("after-restore")) == 200, "AC3 restoring the endpoint restores the journey")
ba = host("broker-absent")
check(denied(guest("broker-absent")) and guest("broker-absent").get("ms", 99999) < 5000 and host_status(ba) is None
      and ba.get("ms", 99999) < 10000, "AC3 with the broker absent, calls fail boundedly",
      guest("broker-absent")["raw"] + str(ba)[:200])
check(host_status(host("broker-restarted")) == 200, "AC3 after a broker restart the journey works again")
check(host_status(host("spend")) == 200 and host_status(host("budget-exhausted")) == 429
      and code(host("budget-exhausted")) == "budget_exhausted", "AC3 the agent's token budget is enforced")

# --- AC4: host-to-guest over the publication only ---------------------------
published = json.loads(read("cases", "inspect-agent.out") or "{}").get("network", {}).get("published", [])
check(len(published) == 1 and published[0].get("guestPort") == 8080, "AC4 the agent has exactly one publication",
      str(published))
listen = read("host-tcp-listen.txt")
hp = ports.get("HP")
check(hp and f"127.0.0.1:{hp} (LISTEN)" in listen and f"*:{hp} " not in listen,
      "AC4 the publication listens on host loopback only")
check("LISTEN" not in read("manager-tcp.txt"), "AC4 the manager has no TCP listener (its API is a Unix socket)",
      read("manager-tcp.txt")[:200])
for name in ("manager-stop", "manager-start", "restart-agent", "restart-other"):
    check(read("cases", f"{name}.exit").strip() == "0", f"AC4 {name} succeeded", read("cases", f"{name}.err")[:200])
amr = host("after-manager-restart")
check(host_status(amr) == 200 and amr["broker"]["result"]["output"] == "echo:after manager restart",
      "AC4 after a manager restart the host-to-guest journey works with the same grants", str(amr)[:200])
check("no-run-secrets" in read("guest", "env-agent-2.out"), "AC4 after restart the agent still has no secrets")
check(guest("other-after-restart").get("status") == 200, "AC4 other's endpoint works after the restart")
allowed = {"t", "endpoint", "vm", "run", "operation", "outcome", "status", "requestBytes", "responseBytes", "upstreamMs",
           "totalMs", "reason", "cancelledUpstream", "remainingConnections", "acceptStopped", "drainMs"}
raw_audit = read("broker", "audit.jsonl")
check(audit and all(set(x) <= allowed for x in audit) and "summarize" not in raw_audit and "echo:" not in raw_audit,
      "AC4 broker audit is metadata only")
check(read("workers-final.txt").strip() == "", "cleanup: no worker processes remain")
after, before = read("keychain-after.txt"), read("keychain-before.txt")
check("keychain absent" in after and after.replace("keychain absent\n", "") == before,
      "cleanup: the temporary keychain is deleted and the search list unchanged")

failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(f"{'PASS' if ok else 'FAIL'} {label}" + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
