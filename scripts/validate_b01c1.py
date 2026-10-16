#!/usr/bin/env python3
"""B01C1 validator (see test-b01c1.sh).

  validate_b01c1.py scan EVIDENCE PRIVDIR ROOTS RT PS_FILE CRASH_LIST > canary-scan.json
  validate_b01c1.py check EVIDENCE

`scan` runs while the key's keychain item exists. It looks for the App's key
(its stored base64 PKCS#1, each PEM's first body line, the DER bytes) and
every token the stand-in minted (raw, base64, hex, and URL-encoded) in every
file: the evidence (the stand-in's capture included, which names tokens
only), the roots, the VM's state, host ps and crash reports. `check` asserts
the acceptance criteria from the evidence alone."""
import base64
import json
import os
import re
import sys
import time

mode, E = sys.argv[1], sys.argv[2]
ALNUM = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
SAFE = ALNUM | set(b"-._~:")


def encoded(value, keep):
    return b"".join(bytes([b]) if b in keep else b"%%%02X" % b for b in value)


def pem_body(path):
    lines = [l.strip() for l in open(path, "rb").read().splitlines()]
    return lines[1:-1]


def scan():
    privdir, roots, rt, ps_file, crash_list = sys.argv[3:8]
    pkcs1 = pem_body(os.path.join(privdir, "app.pem"))
    pkcs8 = pem_body(os.path.join(privdir, "app8.pem"))
    der = base64.b64decode(b"".join(pkcs1))
    stored = base64.b64encode(der)
    forms = {"key/stored": stored, "key/pem-line": pkcs1[0], "key/pkcs8-line": pkcs8[0], "key/der": der,
             "key/hex": der.hex().encode()}
    tokens = [t.strip() for t in open(os.path.join(privdir, "issued"), "rb") if t.strip()]
    for n, token in enumerate(tokens, 1):
        for kind, value in (("raw", token), ("base64", base64.b64encode(token)), ("hex", token.hex().encode()),
                            ("path", encoded(token, SAFE)), ("query", encoded(token, ALNUM))):
            forms[f"token-{n}/{kind}"] = value
    overlap = max(len(f) for f in forms.values())
    hits, files, total = [], 0, 0

    def scan_file(path, label):
        nonlocal files, total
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

    for base in (E, roots, rt):
        for directory, _, names in os.walk(base):
            for name in names:
                path = os.path.join(directory, name)
                if not os.path.islink(path):
                    scan_file(path, os.path.relpath(path, os.path.dirname(base)))
    scan_file(ps_file, "host-ps-arguments")
    for path in [line.strip() for line in open(crash_list) if line.strip()]:
        scan_file(path, "crash:" + os.path.basename(path))
    hits = [dict(t) for t in {tuple(sorted(h.items())) for h in hits}]
    json.dump({"scannedFiles": files, "scannedBytes": total, "tokens": len(tokens), "forms": sorted(forms), "hits": hits},
              sys.stdout, indent=1)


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


def case(name, where="cases"):
    return read(where, f"{name}.exit").strip(), read(where, f"{name}.out") + read(where, f"{name}.err")


def ok(name, where="cases"):
    return case(name, where)[0] == "0"


def load(text, default):
    try:
        return json.loads(text)
    except ValueError:
        return default


TAG, APP_ID = read("tag.txt").strip(), read("app-id.txt").strip()
upstream = [json.loads(l) for l in read("broker", "upstream-capture.jsonl").splitlines() if l.strip()]
audit = [load(l, {}) for l in read("broker", "audit.jsonl").splitlines() if l.strip()]
scan_result = load(read("canary-scan.json"), {})
phase = {p: load(read("guest", f"phase{p}.out"), {}) for p in ("1", "8", "2", "3")}
READ_PERMISSIONS = {"metadata": "read", "contents": "read", "issues": "read", "pull_requests": "read"}
WRITE_PERMISSIONS = dict(READ_PERMISSIONS, issues="write")

# --- AC2, AC4: the template, the key and the policy, through the real koala.
templates = {t.get("name"): t for t in load(read("cases", "policy-templates-json.out"), {}).get("templates", [])}
check(templates.get("github", {}).get("scheme") == "github-app" and templates["github"].get("defaultGroups") == ["read"],
      "policy templates lists github (github-app, read by default)")
# W16's table says `GitHub App`; B01C1's listing said it in full.
listing = read("cases", "policy-templates.out")
check("a GitHub App key, sent as 1-hour tokens it mints" in listing or re.search(r"^github\s.*\sGitHub App\s", listing, re.M),
      "the listing says how")
check(case("policy-create-no-app")[0] == "1" and "needs --app-id and --installation-id" in case("policy-create-no-app")[1],
      "the github template refuses to render without --app-id and --installation-id")
check(read("key-pkcs1-header.txt").strip() == "-----BEGIN RSA PRIVATE KEY-----"
      and read("key-pkcs8-header.txt").strip() == "-----BEGIN PRIVATE KEY-----", "the run's keys are PKCS#1 and PKCS#8 PEM")
reply = load(read("cases", "policy-create.out"), {})
check(ok("policy-create") and reply.get("credentialStored") is True and reply.get("loaded") is True,
      "policy create stored the PKCS#1 PEM key and loaded the policy", case("policy-create")[1][-300:])
check(ok("credential-set-pkcs8"), "credential set stored the PKCS#8 PEM key", case("credential-set-pkcs8")[1][-300:])
garbage = case("credential-set-garbage")
check(garbage[0] == "1" and "nothing was stored" in garbage[1], "a PEM that is not a key is refused, nothing stored",
      garbage[1][-300:])
pkcs8_reply = load(read("cases", "policy-create-pkcs8.out"), {})
check(ok("policy-create-pkcs8") and pkcs8_reply.get("credentialStored") is False and pkcs8_reply.get("loaded") is True,
      "the second policy uses the PKCS#8-stored key, and loads", case("policy-create-pkcs8")[1][-300:])
during = read("keychain-during.txt").split("\n")
check(" present" in during and "-pkcs8 present" in during and "-garbage absent" in during,
      "the keychain had both keys during the run, and never the garbage", str(during))
stored = read("cases", "policy-inspect-json.out")
check(stored and stored == read("cases", "policy-print.out"), "the stored policy equals --print")
policy = load(stored, {})
auth = policy.get("auth", {})
check(auth == {"scheme": "github-app", "credential": f"b01c1-{TAG}", "appId": APP_ID, "installationId": 4242,
               "repositories": ["app"], "permissions": WRITE_PERMISSIONS},
      "the policy: github-app, the run's App and installation, repository app, read plus issues: write", json.dumps(auth))
rules = policy.get("rules", [])
check(len(rules) == 14 and all(r.get("params", {}).get("owner") == ["acme"] and r.get("params", {}).get("repo") == ["app"]
                              for r in rules), "every rule's {owner} and {repo} are limited to acme/app")
human = read("cases", "policy-inspect.out")
check("a GitHub App key: requests carry a 1-hour token minted for app " + APP_ID in human
      and "issues: write" in human and "{path*}" in human, "policy inspect describes the App, the scope and the tail rule")

# --- The VM: internet off, two grants, no token.
spec = load(read("cases", "inspect-created.out"), {}).get("spec", {})
network = spec.get("network", {})
check(network.get("internet") is False and [a.get("name") for a in network.get("allow", [])] == ["gh8", "gh"]
      and not spec.get("secrets"), "the VM: internet off, no secrets, two broker grants")
check(ok("create") and ok("start"), "the VM was created and started", (case("create")[1] + case("start")[1])[-300:])
check("exit=0" not in read("guest", "internet-off.out") and "exit=" in read("guest", "internet-off.out"),
      "no direct way out: wget https://api.github.com fails")
check(phase["1"].get("env") == {"GITHUB_API_URL": "http://gh.broker.koala.internal"},
      "the guest has only GITHUB_API_URL (no GITHUB_TOKEN or GH_TOKEN)", json.dumps(phase["1"].get("env")))


def status(p, name):
    entry = phase[p].get(name, {})
    body = load(entry.get("body") or "{}", {})
    code = body.get("error", {}).get("code") if isinstance(body, dict) and isinstance(body.get("error"), dict) else None
    return entry.get("status"), code, entry


# --- AC5: the journey, and refusals.
for name, want in (("repo", 200), ("file", 200), ("issues", 200), ("comment", 201)):
    check(status("1", name)[0] == want, f"phase 1 {name}: {want}", json.dumps(status("1", name)[2])[:300])
check(phase["1"].get("fileText") == f"koala file {TAG}: docs/guide/intro.md\n", "a nested file through {path*}")
for name, want in (("otherRepo", (403, "not_allowed")), ("otherOwner", (403, "not_allowed")),
                   ("deleteRepo", (403, "not_allowed")), ("mintFromVM", (403, "not_allowed")),
                   ("revokeFromVM", (403, "not_allowed")), ("dotSegments", (400, "bad_target")),
                   ("notInRules", (403, "not_allowed")), ("reflect", (502, "credential_reflected"))):
    got = status("1", name)
    check(got[:2] == want, f"phase 1 {name}: {want[0]} {want[1]} from koala-broker", json.dumps(got[2])[:300])
check(status("8", "read")[0] == 200, "a read through the second grant (the PKCS#8-stored key)")
check(status("2", "read")[0] == 200, "a read after the first token passed its refresh point")
check(status("3", "read")[0] == 401 and status("3", "readAgain")[0] == 200,
      "after the stand-in revoked every token: one 401 passed through, then a fresh token", json.dumps(phase["3"])[:300])

# --- The upstream leg.
mints = [r for r in upstream if r.get("kind") == "mint"]
rest = [r for r in upstream if r.get("kind") == "rest"]
check(len(mints) == 4 and all(m.get("status") == 201 and m.get("jwt") == "verified" for m in mints),
      "four mints, every JWT verified with the App's public key", str([(m.get("status"), m.get("jwt")) for m in mints]))
check(all(m.get("jwtClaims", {}).get("iss") == int(APP_ID) and m.get("jwtClaims", {}).get("lifetime") == 600
          and -62 <= m.get("jwtClaims", {}).get("iatSkew", 0) <= -58 for m in mints),
      "each JWT: iss the App ID (a number), a 600 s lifetime, issued 60 s back")
check(all(m.get("userAgent") == "koala-broker" and m.get("apiVersion") == "2022-11-28" for m in mints),
      "mints carry koala-broker's User-Agent and the API version")
scopes = [m.get("scope") for m in mints]
check(scopes == [{"permissions": WRITE_PERMISSIONS, "repositories": ["app"]},
                 {"permissions": READ_PERMISSIONS, "repositories": ["app"]},
                 {"permissions": WRITE_PERMISSIONS, "repositories": ["app"]},
                 {"permissions": WRITE_PERMISSIONS, "repositories": ["app"]}],
      "each mint asked for its policy's repositories and permissions: gh, gh8, gh after expiry, gh after revoke",
      json.dumps(scopes))
check(all(r.get("token", "").startswith("token-") for r in rest) and not any(r.get("outOfScope") for r in rest),
      "every REST request carried a minted token, within its scope", str({r.get("token") for r in rest}))
tokens = [r.get("token") for r in rest]
check(tokens[:5] == ["token-1"] * 5 and "token-2" in tokens and "token-3" in tokens and "token-3-revoked" in tokens
      and tokens[-1] == "token-4", "token-1 reused across phase 1; token-2 for gh8; token-3 after expiry; token-4 after revoke",
      str(tokens))
check(not any(r.get("path", "").startswith(("/repos/acme/other", "/repos/evil", "/installation"))
              or r.get("method") in ("DELETE", "PUT") for r in rest), "refused requests never reached the stand-in")
check(any(r.get("comment") == f"hello from the VM {TAG}" for r in rest), "the comment arrived (issues: write)")
check(sum(1 for r in rest if r.get("reflected")) == 1, "the reflecting answer was sent once (and refused by the broker)")

# --- Records.
mint_events = [a for a in audit if a.get("event") == "mint"]
check(len(mint_events) == 4 and all(a.get("outcome") == "ok" and 115 <= a.get("lifetimeSeconds", 0) <= 120
                                    and a.get("repositories") == 1 for a in mint_events),
      "the audit log records four mints: lifetime, repository count", str(mint_events)[:300])
requests = [a for a in audit if a.get("event") == "request"]
outcomes = [a.get("outcome") for a in requests]
check("credential_reflected" in outcomes and "upstream_401" in outcomes, "the audit log records the reflection and the 401")
check("/repos/{owner}/{repo}/contents/{path*}" in {a.get("rule") for a in requests}, "the audit log records rule templates")
raw = read("broker", "audit.jsonl") + read("broker", "broker.stderr.log")
check("ghs_" not in raw and "eyJ" not in raw and "koala-brokered" not in raw,
      "the broker's audit log and stderr hold no token, JWT or placeholder")
check(scan_result.get("scannedFiles", 0) > 0 and scan_result.get("tokens") == 4 and scan_result.get("hits") == [],
      f"no key or token form in {scan_result.get('scannedFiles', 0)} files (key: stored, PEM lines, DER, hex; "
      "4 tokens: raw, base64, hex, URL-encoded)", str(scan_result.get("hits"))[:300])

# --- Teardown.
check(all(ok(n) for n in ("policy-rm", "policy-rm-pkcs8", "credential-rm", "credential-rm-pkcs8")),
      "policies and credentials removed")
for name in ("keychain-after-rm.txt", "keychain-after.txt"):
    lines = read(name).split("\n")
    check(" absent" in lines and "-pkcs8 absent" in lines and "-garbage absent" in lines, f"{name}: every item is gone")
waited = int(read("exit-wait-halfseconds.txt").strip() or 0) / 2
check(read("workers-final.txt").strip() == "" and read("broker", "pids-final.txt").strip() == "",
      f"no worker or broker remains ({waited:.1f} s after the manager stopped)")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])
started, finished = int(read("started-epoch.txt") or 0), int(read("ended-epoch.txt") or 0)
sleeps = []
for line in read("pmset-sleep.txt").splitlines():
    try:
        at = time.mktime(time.strptime(line[:19], "%Y-%m-%d %H:%M:%S"))
    except ValueError:
        continue
    if started <= at <= finished and " Sleep " in line:
        sleeps.append(line[:60])
check(not sleeps, f"the Mac did not sleep during the run ({finished - started} s)", str(sleeps))

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
