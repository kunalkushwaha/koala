#!/usr/bin/env python3
"""B01A2c validator (policy management; the scan is B01A2b's).

  CANARY_FILE=... validate_b01a2b.py scan EVIDENCE ROOTS RT PS_FILE CRASH_LIST > canary-scan.json
  validate_b01a2b.py check EVIDENCE

`scan` runs while the login-keychain canary still exists and records names and
counts only. `check` asserts the journey from the evidence alone."""
import base64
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
    capture_name = os.path.join(E, "broker", "upstream-capture.jsonl")
    hits, files, total, largest = [], 0, 0, 0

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
                    hits.extend({"file": label, "form": n} for n, f in forms.items() if f in window)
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
                if path == capture_name or os.path.islink(path):
                    continue
                scan_file(path, os.path.relpath(path, os.path.dirname(base)))
    scan_file(ps_file, "host-ps-arguments")
    for path in [line.strip() for line in open(crash_list) if line.strip()]:
        scan_file(path, "crash:" + os.path.basename(path))
    hits = [dict(t) for t in {tuple(sorted(h.items())) for h in hits}]
    requests, auth_ok, stray = 0, True, []
    for line in open(capture_name, "rb"):
        record = json.loads(line)
        headers = {k.lower(): v for k, v in record.get("headers", {}).items()}
        if "method" in record:
            requests += 1
            auth_ok &= headers.get("authorization", "").encode() == b"Bearer " + canary
        rest = dict(record)
        if "headers" in rest:
            rest["headers"] = {k: v for k, v in rest["headers"].items() if k.lower() != "authorization"}
        if any(f in json.dumps(rest).encode() for f in forms.values()):
            stray.append(record.get("fixture"))
    json.dump({"scannedFiles": files, "scannedBytes": total, "largestFile": largest, "hits": hits,
               "upstreamRequests": requests, "upstreamAuthorizationIsCredential": auth_ok,
               "upstreamStray": stray}, sys.stdout, indent=1)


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
    return read("guest", f"{name}.out")


def exit_of(name):
    m = re.search(r"exit=(\d+)", guest(name))
    return int(m.group(1)) if m else None


def case_json(name):
    try:
        return json.loads(read("cases", f"{name}.out"))
    except ValueError:
        return {}


scan_result = json.loads(read("canary-scan.json") or "{}")
code = lambda name: read("cases", f"{name}.exit").strip()

check(code("policy-validate-bad") != "0" and "invalid policy" in read("cases", "policy-validate-bad.err"),
      "policy validate refuses a bad file locally", read("cases", "policy-validate-bad.err")[:200])
check(code("policy-validate") == "0" and case_json("policy-validate").get("name") == "b01a2c-test", "policy validate accepts the policy")
added = case_json("policy-add")
check(code("policy-add") == "0" and added.get("name") == "b01a2c-test" and added.get("loaded") is True,
      "policy add stores it and the broker loads it", read("cases", "policy-add.out")[:300])
listed = case_json("policy-list").get("policies", [])
check([p["name"] for p in listed] == ["b01a2c-test"] and listed[0]["disabled"] is False, "policy list shows it, enabled")
check('"name": "b01a2c-test"' in read("cases", "policy-inspect.out") and "credential" in read("cases", "policy-inspect.out")
      and not any(len(x) > 30 and x.startswith("b2") for x in re.findall(r"[A-Za-z0-9]+", read("cases", "policy-inspect.out"))),
      "policy inspect shows the stored document (names a credential, holds none)")
check(code("start-agent") == "0" and "echo:m-b01a2c-one" in guest("chat-1"), "a VM uses the added policy")
runs = case_json("status-1").get("runs", [])
check(case_json("status-1").get("running") is True and runs and runs[0]["grants"][0]["requests"] >= 1,
      "policy status shows per-VM counters", read("cases", "status-1.out")[:300])
disabled = case_json("policy-disable")
check(code("policy-disable") == "0" and disabled.get("cancelled", 0) >= 1 and "policy_disabled" in guest("stream-disabled"),
      "policy disable cancels a live stream", guest("stream-disabled")[-300:] + read("cases", "policy-disable.out"))
check("503" in guest("while-disabled") and exit_of("while-disabled") != 0, "a disabled policy refuses new requests (503)", guest("while-disabled")[:200])
pid1, pid2 = read("broker", "pid-1.txt").strip(), read("broker", "pid-2.txt").strip()
check(pid1 and pid2 and pid1 != pid2 and "503" in guest("disabled-after-kill"),
      "the disable survives a broker kill and restart", f"{pid1}->{pid2} {guest('disabled-after-kill')[:120]}")
check([p["disabled"] for p in case_json("policy-list-disabled").get("policies", [])] == [True], "policy list shows it disabled")
check(code("policy-enable") == "0" and "echo:m-b01a2c-two" in guest("after-enable"), "policy enable restores access")
check(code("policy-replace") == "0" and "403" in guest("after-replace") and exit_of("after-replace") != 0,
      "a replaced policy takes effect at once (model-a no longer allowed)", guest("after-replace")[:200])
check(code("policy-restore") == "0" and "echo:m-b01a2c-four" in guest("after-restore"), "restoring the policy restores access")
check(code("policy-rm") == "0" and "503" in guest("after-rm") and exit_of("after-rm") != 0,
      "policy rm removes access from the live run at once", guest("after-rm")[:200])
check(code("start-after-rm") != "0" and "GRANT_REQUIRED" in read("cases", "start-after-rm.out") + read("cases", "start-after-rm.err"),
      "after policy rm the VM's next start fails with GRANT_REQUIRED")
check(code("policy-inspect-after-rm") != "0", "a removed policy is gone")
check(code("credential-rm") == "0" and read("keychain-after-rm.txt").strip() == "absent", "credential rm deletes the broker's item")
check(scan_result.get("hits") == [] and scan_result.get("scannedFiles", 0) >= 100 and scan_result.get("upstreamAuthorizationIsCredential")
      and scan_result.get("upstreamStray") == [], "the canary is only in the upstream Authorization header",
      f"files={scan_result.get('scannedFiles')} hits={str(scan_result.get('hits'))[:200]}")
raw_audit = read("broker", "audit.jsonl")
check({"disable", "enable", "policies"} <= {json.loads(l).get("event") for l in raw_audit.splitlines() if l.strip()}
      and not any(s in raw_audit for s in ("m-b01a2c", "model-a", "fixture")), "audit records policy events, metadata only")
check(read("workers-final.txt").strip() == "" and read("broker", "pids-final.txt").strip() == "", "no worker or broker remains")
check(read("keychain-after.txt").strip() == "absent", "cleanup: the login-keychain canary is gone")

failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(f"{'PASS' if ok else 'FAIL'} {label}" + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
