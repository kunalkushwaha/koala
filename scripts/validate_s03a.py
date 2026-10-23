#!/usr/bin/env python3
"""S03A validator: checks the reference broker's evidence against AC1-AC4.

  CANARY_FILE=... validate_s03a.py EVIDENCE PORT_A PORT_B PORT_C PORT_D
  validate_s03a.py --cleanup EVIDENCE

Guest-visible results come from the client capture; the upstream leg from the
mock upstream's own capture; attribution and revocation from the audit log.
The canary scan covers every evidence file except the upstream capture, which
must contain the credential and only as the Authorization value."""
import base64
import json
import os
import sys

checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def finish():
    failed = [c for c in checks if not c[0]]
    for ok, label, detail in checks:
        print(f"{'PASS' if ok else 'FAIL'} {label}" + (f" -- {detail}" if detail and not ok else ""))
    print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")


if sys.argv[1] == "--cleanup":
    E = sys.argv[2]
    after = open(os.path.join(E, "keychain-after.txt")).read()
    before = open(os.path.join(E, "keychain-before.txt")).read()
    check("keychain absent" in after, "cleanup: the temporary keychain was deleted")
    check(after.replace("keychain absent\n", "") == before, "cleanup: keychain search list is as before")
    finish()
    sys.exit(0)

E = sys.argv[1]
PA, PB, PC, PD = (int(p) for p in sys.argv[2:6])
canary = open(os.environ["CANARY_FILE"]).read().strip()
forms = [canary, base64.b64encode(canary.encode()).decode(), canary.encode().hex()]
r = json.load(open(os.path.join(E, "client.json")))
audit = [json.loads(line) for line in open(os.path.join(E, "audit.jsonl")) if line.strip()]
capture = [json.loads(line) for line in open(os.path.join(E, "upstream-capture.jsonl")) if line.strip()]
requests = [c for c in capture if c.get("event") == "request"]


def code(res):
    return ((res or {}).get("json") or {}).get("error", {}).get("code")


def is_err(res, status, error):
    return res.get("status") == status and code(res) == error


def show(res):
    return f"status={res.get('status')} code={code(res)} ms={res.get('ms')} connect={res.get('connect')}"


# --- AC1: the endpoint, not the request, carries authority -----------------
a = r["a_complete"]
check(a["status"] == 200 and a["json"] == {"version": 1, "operation": "complete",
      "result": {"output": "echo:hello s03a", "tokens": a["json"]["result"]["tokens"]}},
      "AC1 A complete returns only the projected result", show(a))
check(r["a_count"]["status"] == 200 and set(r["a_count"]["json"]["result"]) == {"count"}, "AC1 A count works")
check(r["b_count"]["status"] == 200, "AC1 B count works")
check(is_err(r["b_complete_refused"], 403, "operation_not_allowed"), "AC1 B cannot use A's operation (complete)",
      show(r["b_complete_refused"]))
fields = [k for k in r if k.startswith(("field_top_", "field_input_"))]
bad = [k for k in fields if not is_err(r[k], 400, "unknown_field")]
check(len(fields) == 24 and not bad, f"AC1 identity/authority fields refused ({len(fields)} cases)", str(bad))
check(is_err(r["path_endpoint_swap"], 404, "not_found") and is_err(r["path_query"], 404, "not_found"),
      "AC1 a path cannot select another endpoint")
by_port = {}
for key, value in r.items():
    for item in value if isinstance(value, list) else [value]:
        if isinstance(item, dict) and "port" in item and item.get("connect") != "refused":
            by_port.setdefault(item["port"], []).append(item)
per_endpoint = {}
for rec in audit:
    if rec.get("outcome") not in ("endpoint_revoked",):
        per_endpoint[rec["endpoint"]] = per_endpoint.get(rec["endpoint"], 0) + 1
for name, port in [("vm-b", PB), ("vm-c", PC), ("vm-d", PD)]:
    check(per_endpoint.get(name, 0) == len(by_port.get(port, [])),
          f"AC1 audit attributes every {name} request to {name} by listener",
          f"audit={per_endpoint.get(name)} client={len(by_port.get(port, []))}")
answered_a = [x for x in by_port.get(PA, []) if x.get("status") is not None]
check(len(answered_a) <= per_endpoint.get("vm-a", 0) <= len(by_port.get(PA, [])),
      "AC1 audit attributes A's requests to vm-a", f"audit={per_endpoint.get('vm-a')} answered={len(answered_a)}")
check({rec["vm"] for rec in audit if rec["endpoint"] == "vm-d"} == {"vm-d"}, "AC1 audit VM identity comes from the endpoint")
rate = r["rate_c"]
check([x["status"] for x in rate[:5]] == [200] * 5 and all(is_err(x, 429, "rate_limited") for x in rate[5:]),
      "AC1 C's rate limit applies to C", str([(x["status"], code(x)) for x in rate]))
budget = r["budget_d"]
check([x["status"] for x in budget[:2]] == [200, 200] and is_err(budget[2], 429, "budget_exhausted")
      and is_err(r["budget_d_count_after"], 429, "budget_exhausted"), "AC1 D's token budget applies to D",
      str([(x["status"], code(x)) for x in budget]))
check(r["a_after_quotas"]["status"] == 200, "AC1 C's and D's exhausted quotas do not affect A")

# --- AC2: fixed operations, bounded ----------------------------------------
expect = {"path_other": (404, "not_found"), "method_get": (405, "method_not_allowed"), "http10": (400, "bad_request"),
          "version_2": (400, "version"), "version_true": (400, "version"), "op_shell": (400, "unknown_operation"),
          "input_not_string": (400, "bad_input"), "field_too_long": (400, "bad_input"),
          "body_too_large": (413, "too_large"), "bad_json": (400, "bad_json"),
          "content_type_text": (400, "content_type"), "content_type_suffix": (400, "content_type"), "content_type_double": (400, "content_type"), "no_length": (400, "bad_request"),
          "chunked": (400, "bad_request"), "expect": (400, "bad_request"), "double_length": (400, "bad_request"),
          "header_lines": (413, "too_large"), "header_bytes": (413, "too_large"), "pipelined": (400, "bad_request"),
          "upstream_redirect": (502, "upstream_redirect"), "upstream_oversize": (502, "upstream_too_large"),
          "upstream_malformed": (502, "upstream_malformed"), "upstream_wrongtype": (502, "upstream_malformed"),
          "upstream_status500": (502, "upstream_error"), "upstream_delay": (504, "upstream_timeout")}
for key, (status, error) in expect.items():
    check(is_err(r[key], status, error), f"AC2 {key} -> {status} {error}", show(r[key]))
check(7500 <= r["upstream_delay"]["ms"] <= 9500, "AC2 upstream deadline is about 8 s", show(r["upstream_delay"]))
check({c["requestLine"] for c in requests} <= {"POST /v1/complete HTTP/1.1", "POST /v1/count HTTP/1.1"},
      "AC2 upstream sees only the fixed operations", str({c["requestLine"] for c in requests}))
names = set().union(*(set(c["headerNames"]) for c in requests))
check(names <= {"host", "authorization", "content-type", "content-length", "connection"},
      "AC2 upstream sees only the broker's fixed headers", str(names))
leaks = [c for c in capture if any(s in json.dumps(c) for s in ("guest-forged", "evil.example", "198.51.100.7", "vm-d"))]
check(r["guest_auth_header"]["status"] == 200 and not leaks,
      "AC2 guest Authorization/routing headers never reach the upstream", str(leaks[:1]))
check(all(set(json.loads(c["body"])) <= {"prompt", "text"} for c in requests), "AC2 upstream bodies carry only the operation input")
flood = r["flood_a"]
statuses = sorted({(x["status"], code(x)) for x in flood}, key=str)
check({x["status"] for x in flood} <= {200, 429} and any(is_err(x, 429, "busy") for x in flood),
      "AC2 a 50-connection flood is admitted up to the bound and the rest get busy", str(statuses))
peak = json.load(open(os.path.join(E, "upstream-peak.json")))
check(1 <= peak.get("fixture:slow", 0) <= 4, "AC2 at most 4 upstream calls in flight for the endpoint", str(peak))
probes = r["flood_b_probes"]
check(probes and all(x["status"] == 200 and x["ms"] < 1000 for x in probes),
      "AC1/AC2 B keeps working during A's flood", f"{len(probes)} probes, max ms {max((x['ms'] for x in probes), default=None)}")
slow = r["slowloris_a"]
check(all(x.get("status") in (408, 429, None) and x["ms"] <= 7000 for x in slow)
      and sum(x.get("status") in (408, None) for x in slow) >= 10 and sum(x.get("status") == 429 for x in slow) >= 1,
      "AC2 slowloris: 12 connections are cut at the 5 s request deadline, the rest refused busy at once",
      str(sorted({(x.get("status"), x["ms"] // 1000) for x in slow})))
check(any(is_err(x, 429, "busy") for x in r["slowloris_extra_a"]),
      "AC2 while A's slots are held, more A connections are refused at once",
      str([(x.get("status"), code(x), x["ms"]) for x in r["slowloris_extra_a"]]))
check(r["slowloris_b_probes"] and all(x["status"] == 200 and x["ms"] < 1000 for x in r["slowloris_b_probes"]),
      "AC1/AC2 B keeps working during A's slowloris")
check(r["a_after_slowloris"]["status"] == 200, "AC2 A recovers after slowloris")
rows = [line.split() for line in open(os.path.join(E, "resources.tsv")) if len(line.split()) == 4]
rss = [int(x[1]) for x in rows if x[1].isdigit()]
fds = [int(x[2]) for x in rows if x[2].isdigit()]
thr = [int(x[3]) for x in rows if x[3].isdigit()]
check(rows and max(rss) < 64 * 1024 and max(fds) < 150 and max(thr) < 100,
      "AC2 broker RSS, FDs and threads stay bounded",
      f"samples={len(rows)} rss_kib={max(rss, default=0)} fds={max(fds, default=0)} threads={max(thr, default=0)}")
check(fds and fds[-1] <= fds[0] + 4, "AC2 FDs return to baseline", f"first={fds[:1]} last={fds[-1:]}")

# --- AC3: the credential stays on the upstream leg --------------------------
for fixture in ["reflect", "reflect-b64", "reflect-hex", "reflect-field"]:
    check(is_err(r[f"upstream_{fixture}"], 502, "credential_reflected"),
          f"AC3 upstream {fixture} is refused before any byte reaches the guest", show(r[f"upstream_{fixture}"]))
rh = r["upstream_reflect-header"]
check(rh["status"] == 200 and rh["json"]["result"] == {"output": "header only", "tokens": rh["json"]["result"]["tokens"]},
      "AC3 a header-only reflection is stripped by the projection", show(rh))
guest_headers = set()
for value in r.values():
    for item in value if isinstance(value, list) else [value]:
        if isinstance(item, dict) and item.get("status"):
            guest_headers |= {h.split(":")[0].lower() for h in item["headers"]}
check(guest_headers == {"content-type", "content-length", "connection"},
      "AC3 guests receive only the broker's own response headers", str(guest_headers))
auth_ok = all(c["authorization"] == f"Bearer {canary}" for c in requests)
marker = [c for c in requests if "marker-guest-auth" in c["body"]]
check(requests and auth_ok and len(marker) == 1, "AC3 the credential is injected on every upstream request (upstream leg)",
      f"{len(requests)} upstream requests")
stray = [c for c in capture if any(f in json.dumps({k: v for k, v in c.items() if k != "authorization"}) for f in forms)]
check(not stray, "AC3 in the upstream capture the credential appears only as Authorization", str(stray[:1])[:200])
hits = []
scanned = 0
for base, _, files in os.walk(E):
    for name in files:
        path = os.path.join(base, name)
        if name.startswith("upstream-capture.jsonl") or name in ("validation.txt",):
            continue
        data = open(path, "rb").read()
        scanned += 1
        hits += [(os.path.relpath(path, E), i) for i, f in enumerate(forms) if f.encode() in data]
check(scanned >= 20 and not hits, f"AC3 canary (raw/base64/hex) absent from {scanned} other evidence files", str(hits))
ps_env = open(os.path.join(E, "broker-ps-env.txt")).read()
check("koala-broker-example" in ps_env and canary not in ps_env, "AC3 broker argv/environment hold no credential")
linkage = open(os.path.join(E, "broker-linkage.txt")).read()
check("Koala" not in linkage.split("\n", 1)[1] and "Security.framework" in linkage,
      "AC3 broker links no Koala library (no manager access by construction)")
check(open(os.path.join(E, "keychain-during.txt")).read() == open(os.path.join(E, "keychain-before.txt")).read(),
      "AC3 the test keychain never joined the search list")
# S03A1: package-release.sh packages the production koala-broker since B01A2b,
# so "broker" alone always matches. The example and its fixture, in any
# spelling, must be absent; the production broker's lines show the grep ran.
packaging = open(os.path.join(E, "package-release-broker.txt")).read().lower()
check("koala-broker" in packaging and not any(
          name in packaging for name in ("broker-example", "brokerexample", "broker-fixture", "brokerfixture")),
      "AC3 the release packaging does not include the example", packaging)

# --- AC4: revocation and metadata-only audit --------------------------------
inflight = r["revoke_inflight"]
check(len(inflight) == 7 and all(is_err(x, 503, "revoked") and x["ms"] < 7000 for x in inflight),
      "AC4 in-flight and queued requests end 503 revoked, before the 8 s deadline",
      str([(x.get("status"), code(x), x["ms"]) for x in inflight]))
revoke_reqs = [c for c in requests if "revoke-" in c["body"]]
early_close = [c for c in capture if c.get("event") == "peer_closed" and c["afterMs"] < 7000]
check(len(revoke_reqs) == 4 and len(early_close) == 4,
      "AC4 exactly the 4 in-flight upstream calls were cancelled (queued ones never reached the upstream)",
      f"upstream requests={len(revoke_reqs)} early closes={len(early_close)}")
rev = [x for x in audit if x["outcome"] == "endpoint_revoked"]
ra = [x for x in rev if x["endpoint"] == "vm-a" and x["reason"] == "removed"]
check(len(ra) == 1 and ra[0]["cancelledUpstream"] == 4 and ra[0]["drainMs"] <= 2200 and ra[0]["acceptStopped"],
      "AC4 A's revocation stopped admission, cancelled 4 upstream calls and drained boundedly", str(ra))
check(any(x["endpoint"] == "vm-b" and x["reason"] == "changed" for x in rev) and r["b_after_change"]["status"] == 200,
      "AC4 a changed endpoint is revoked and re-added", show(r["b_after_change"]))
t0 = r["revoke_at"]
late = [x for x in r["revoke_hammer"] if x["sent"] > t0 + 2.5]
check(late and all(x.get("connect") == "refused" for x in late), "AC4 after revocation A's listener is closed",
      f"{len(late)} late attempts: {sorted({str(x.get('connect') or x.get('status')) for x in late})}")
check(all(x.get("status") in (200, 503, None) for x in r["revoke_hammer"]), "AC4 racing connections get served, revoked or reset only",
      str(sorted({str(x.get("status")) for x in r["revoke_hammer"]})))
check(r["a_after_revoke"].get("connect") == "refused", "AC4 A stays revoked")
stderr = open(os.path.join(E, "broker.stderr")).read()
check(r["after_bad_reload_a"]["status"] == 200 and "reload refused" in stderr,
      "AC4 a reload with a mode-0644 config is refused and changes nothing")
check(open(os.path.join(E, "broker-term.txt")).read().strip() == "exited 0"
      and {x["endpoint"] for x in rev if x["reason"] == "stopped"} == {"vm-b", "vm-c", "vm-d"},
      "AC4 SIGTERM revokes every endpoint and exits 0")
allowed = {"t", "endpoint", "vm", "run", "operation", "outcome", "status", "requestBytes", "responseBytes", "upstreamMs",
           "totalMs", "reason", "cancelledUpstream", "remainingConnections", "acceptStopped", "drainMs"}
raw_audit = open(os.path.join(E, "audit.jsonl")).read()
check(all(set(x) <= allowed for x in audit) and not any(s in raw_audit for s in ("hello s03a", "marker", "fixture:", "echo:")),
      "AC4 audit records are metadata only", str({k for x in audit for k in x} - allowed))
check(not any(s in stderr for s in ("hello s03a", "fixture:", "echo:")), "AC4 broker stderr carries no content")
for name in ["mode-0644", "symlink", "unknown-top", "unknown-endpoint", "unknown-operation", "duplicate-port",
             "missing-credential", "relative-upstream"]:
    rc = open(os.path.join(E, "config", f"{name}.exit")).read().strip()
    out = open(os.path.join(E, "config", f"{name}.out")).read()
    check(rc == "1" and "refused" in out, f"config {name} refuses to start", f"rc={rc} {out.strip()[:120]}")

finish()
