#!/usr/bin/env python3
"""R02M validator: the broker from an installed release (see test-r02m.sh).

  CANARY_FILE=... validate_r02m.py scan EVIDENCE INSTALL_ROOT PS_FILE > canary-scan.json
  validate_r02m.py check EVIDENCE"""
import base64
import json
import os
import sys
import time

mode, E = sys.argv[1], sys.argv[2]

if mode == "scan":
    install, ps_file = sys.argv[3:5]
    canary = open(os.environ["CANARY_FILE"]).read().strip().encode()
    forms = {"raw": canary, "base64": base64.b64encode(canary), "hex": canary.hex().encode()}
    overlap = max(len(f) for f in forms.values())
    capture = os.path.join(E, "upstream-capture.jsonl")
    hits, files, total, large = [], 0, 0, []
    paths = [(ps_file, "host-ps-arguments")]
    for base in (E, install):
        for directory, _, names in os.walk(base):
            for name in names:
                path = os.path.join(directory, name)
                if path != capture and not os.path.islink(path):
                    paths.append((path, os.path.relpath(path, os.path.dirname(base))))
    for path, label in paths:
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as handle:
                tail = b""
                while chunk := handle.read(8 << 20):
                    window = tail + chunk
                    hits.extend({"file": label, "form": n} for n, f in forms.items() if f in window)
                    tail = window[-overlap:]
        except OSError:
            continue
        files += 1; total += size
        if size >= 64 << 20:
            large.append(label)
    requests = [json.loads(line) for line in open(capture, "rb")] if os.path.exists(capture) else []
    auth = [{k.lower(): v for k, v in r.get("headers", {}).items()}.get("authorization", "") for r in requests]
    json.dump({"scannedFiles": files, "scannedBytes": total, "largeFiles": large,
               "hits": [dict(t) for t in {tuple(sorted(h.items())) for h in hits}],
               "upstreamRequests": len(requests),
               "upstreamAuthorizationIsCredential": bool(requests) and all(a.encode() == b"Bearer " + canary for a in auth)},
              sys.stdout, indent=1)
    sys.exit(0)

checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def case(name):
    return read("cases", f"{name}.exit").strip(), read("cases", f"{name}.out") + read("cases", f"{name}.err")


def ok(name):
    return case(name)[0] == "0"


version = read("cases", "version.out").strip()
check(ok("install") and '"action":"installed"' in read("cases", "install.out"),
      f"the archive installs into a test root ({version})", case("install")[1][-300:])
check("  manager    running, build" in read("cases", "system-info.out"), "the installed manager runs",
      read("cases", "system-info.out"))
try:
    templates = [t["name"] for t in json.loads(read("cases", "policy-templates.out"))["templates"]]
except (ValueError, KeyError):
    templates = []
check(templates == ["anthropic", "openai"], "AC4 the installed koala has the built-in templates", str(templates))
try:
    created = json.loads(read("cases", "policy-create.out"))
except ValueError:
    created = {}
check(created.get("credentialStored") is True and created.get("loaded") is True
      and read("keychain-during.txt").strip() == "present",
      "AC4 `policy create` stored the canary in the login keychain through the installed broker, and the policy loaded",
      str(created) + case("policy-create")[1][-200:])
check(ok("create") and "internet off" in case("create")[1] and "broker ai -> policy r02m-ai" in case("create")[1]
      and ok("start"), "AC4 a lean VM with internet off and the broker grant starts", case("create")[1][-300:])
check("  internet   off" in read("cases", "inspect.out") and "broker ai -> policy r02m-ai" in read("cases", "inspect.out"),
      "the readable `inspect` shows the grant", read("cases", "inspect.out")[:500])
check(read("cases", "guest-env.out").split() == ["OPENAI_API_KEY=koala-brokered",
                                                "OPENAI_BASE_URL=http://ai.broker.koala.internal/v1"],
      "AC4 the guest has only the placeholder key", read("cases", "guest-env.out"))
try:
    reply = json.loads(read("cases", "guest-call.out"))["choices"][0]["message"]["content"]
except (ValueError, KeyError, IndexError, TypeError):
    reply = read("cases", "guest-call.out")[:200]
check(ok("guest-call") and reply.startswith("Stand-in model reply to: hello m-r02m-"),
      "AC4 the guest reached the model through the installed broker", reply + case("guest-call")[1][-200:])
refused = read("cases", "guest-refused.out")
check("403" in refused and not refused.strip().endswith("exit=0"), "AC4 a model the policy does not pin is refused", refused)
check(not read("cases", "guest-internet.out").strip().endswith("exit=0"), "AC4 the VM has no internet",
      read("cases", "guest-internet.out"))
scan = json.loads(read("canary-scan.json") or "{}")
check(scan.get("hits") == [] and scan.get("scannedFiles", 0) > 0 and scan.get("largeFiles"),
      f"AC4 the canary is in none of {scan.get('scannedFiles')} files ({scan.get('scannedBytes', 0) / 2**30:.1f} GiB, "
      f"the VM's disk among them), host ps included", str(scan.get("hits")))
check(scan.get("upstreamRequests") == 1 and scan.get("upstreamAuthorizationIsCredential") is True,
      "AC4 exactly the one allowed request reached the upstream, carrying the canary", str(scan))
for name in ("stop", "rm", "policy-rm", "credential-rm", "purge"):
    check(ok(name), f"teardown: {name} succeeds", case(name)[1][-200:])
check(read("keychain-after-rm.txt").strip() == "absent" and read("keychain-after.txt").strip() == "absent",
      "the login-keychain canary is gone")
check(read("processes-final.txt").strip() == "", "no process from the test root remains")
started, finished = int(read("started-epoch.txt") or 0), int(read("ended-epoch.txt") or 0)
sleeps = []
for line in read("pmset-sleep.txt").splitlines():
    try:
        at = time.mktime(time.strptime(line[:19], "%Y-%m-%d %H:%M:%S"))
    except ValueError:
        continue
    if started <= at <= finished and (" Sleep " in line or "DarkWake" in line):
        sleeps.append(line[:70])
check(not sleeps, f"the Mac did not sleep during the run ({finished - started} s)", str(sleeps))

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
