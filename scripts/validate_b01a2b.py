#!/usr/bin/env python3
"""B01A2b validator.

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


def inspect(name):
    try:
        return json.loads(read("cases", f"{name}.out"))
    except ValueError:
        return {}


scan_result = json.loads(read("canary-scan.json") or "{}")
spec = json.loads(read("cases", "agent.json"))["spec"]

# AC1 / AC2: a secret-free, internet-off VM reaches its upstream through the broker.
check(spec["secrets"] == [] and spec["shares"] == [] and spec["network"]["internet"] is False
      and spec["network"]["allow"] == [{"kind": "broker", "name": "openai", "policy": "b01a2b-test"}],
      "the VM has secrets [], no shares, internet off and exactly one broker grant")
check(read("cases", "start-agent.exit").strip() == "0", "the VM starts with a broker grant", read("cases", "start-agent.err")[:200])
brokers = inspect("inspect-agent").get("network", {}).get("brokers", [])
check(len(brokers) == 1 and brokers[0].get("name") == "openai.broker.koala.internal", "inspect shows the broker grant", str(brokers))
env = guest("env")
check("OPENAI_BASE_URL=http://openai.broker.koala.internal/v1" in env and "OPENAI_API_KEY=koala-brokered" in env,
      "AC4 the policy's guest environment reaches exec", env)
# B01A2B1: an answer line, wherever it is (the server line is 192.168.127.1:53).
check(re.search(r"^Address:\s+198\.19\.0\.1\s*$", guest("dns"), re.M) is not None,
      "guest DNS resolves the broker alias", guest("dns"))
check("echo:m-b01a2b-one" in guest("chat-1") and exit_of("chat-1") == 0,
      "AC2 the guest's call reaches the upstream through the broker (internet off)", guest("chat-1")[:200])
check("502" in guest("reflect") and exit_of("reflect") != 0, "a reflected credential is refused (502)", guest("reflect")[:200])
check("403" in guest("model-b") and exit_of("model-b") != 0, "the policy's fieldAllow is enforced through the VM path", guest("model-b")[:200])
for name in ("port-443", "port-8080"):
    check("HTTP/1.1" not in guest(name) and exit_of(name) != 0, f"AC2 {name} on the broker alias is denied", guest(name)[:200])
check(guest("internet").strip() == "denied", "the internet stays off")
check("no-run-secrets" in guest("secrets"), "the VM has no /run/secrets")

# AC3: the App-Sandboxed broker, its login-keychain credential, no listener.
check(read("broker", "sandbox-check.txt").strip() == "1", "AC3 koala-broker runs in the App Sandbox (sandbox_check)",
      read("broker", "sandbox-check.txt"))
ent = read("broker", "entitlements.plist")
check("com.apple.security.app-sandbox" in ent and "network.client" in ent and "network.server" not in ent,
      "AC3 the broker bundle carries app-sandbox and network.client only")
check("LISTEN" not in read("broker", "lsof-inet.txt"), "AC2 koala-broker has no listening socket (no host endpoint)",
      read("broker", "lsof-inet.txt")[:300])
check(read("cases", "credential-set.exit").strip() == "0" and '"exists"' in read("cases", "credential-inspect.out"),
      "AC5 `koala credential set` stored the key through the broker", read("cases", "credential-set.err")[:200])
check(read("keychain-during.txt").strip() == "present" and scan_result.get("upstreamRequests", 0) >= 3
      and scan_result.get("upstreamAuthorizationIsCredential") and scan_result.get("upstreamStray") == [],
      "AC3 the broker read the credential from the login keychain and sent it only as Authorization",
      f"requests={scan_result.get('upstreamRequests')} stray={scan_result.get('upstreamStray')}")
check(scan_result.get("hits") == [] and scan_result.get("scannedFiles", 0) >= 100 and scan_result.get("largestFile", 0) >= 64 << 20,
      "the canary is nowhere else (evidence, VM disk and state, logs, ps, crash reports)",
      f"files={scan_result.get('scannedFiles')} hits={str(scan_result.get('hits'))[:200]}")

# AC3: broker crash recovered without a VM restart.
pid1, pid2 = read("broker", "pid-1.txt").strip(), read("broker", "pid-2.txt").strip()
run1 = read("cases", "run-id-1.txt").strip()
run2 = inspect("inspect-agent-2").get("currentRunId")
check(pid1 and pid2 and pid1 != pid2, "AC3 the manager restarted koala-broker after SIGKILL", f"{pid1} -> {pid2}")
check(run1 and run2 == run1, "AC3 the VM kept the same run (no restart)", f"{run1} vs {run2}")
check("echo:m-b01a2b-two" in guest("chat-after-kill") and exit_of("chat-after-kill") == 0,
      "AC3 the same run's broker calls work again after the restart", guest("chat-after-kill")[:200])

# AC4: refusal, stop/start, cleanup.
check(read("cases", "start-refused.exit").strip() != "0"
      and "GRANT_REQUIRED" in read("cases", "start-refused.out") + read("cases", "start-refused.err")
      and inspect("inspect-refused").get("observedState") == "Failed",
      "AC4 an unknown policy fails the start with GRANT_REQUIRED", read("cases", "start-refused.err")[:300])
check(read("cases", "start-agent-2.exit").strip() == "0" and "echo:m-b01a2b-three" in guest("chat-after-restart")
      and "OPENAI_BASE_URL=" in guest("env-2"), "AC4 a stopped and restarted VM attaches again")
audit = [json.loads(line) for line in read("broker", "audit.jsonl").splitlines() if line.strip()]
events = {x.get("event") for x in audit}
check({"attach", "detach", "request"} <= events, "AC4 the broker audit records attach, request and detach", str(sorted(e for e in events if e)))
raw_audit = read("broker", "audit.jsonl")
check(not any(s in raw_audit for s in ("m-b01a2b", "model-a", "fixture")), "the audit is metadata only")
check(read("workers-final.txt").strip() == "" and read("broker", "pids-final.txt").strip() == "",
      "no worker or broker process remains after the manager stops")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])
check(read("cases", "credential-rm.exit").strip() == "0" and read("keychain-after-rm.txt").strip() == "absent"
      and read("cases", "credential-inspect-after.exit").strip() != "0",
      "AC5 `koala credential rm` deletes the broker's item (checked with `security`)")
check(read("keychain-after.txt").strip() == "absent", "cleanup: the login-keychain canary was deleted and checked")

failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(f"{'PASS' if ok else 'FAIL'} {label}" + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
