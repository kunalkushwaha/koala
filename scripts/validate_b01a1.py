#!/usr/bin/env python3
"""B01A1 validator: koala-broker engine evidence against AC1-AC5.

  validate_b01a1.py EVIDENCE PRIV       (PRIV holds the four canary files)
  validate_b01a1.py --cleanup EVIDENCE

Guest-visible results come from the driver; the upstream leg from the TLS
upstream's own capture; attribution and outcomes from the audit. The canary
scan covers every evidence file except the upstream capture, which must hold
each credential only where its scheme puts it."""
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
    check("keychain absent" in after, "cleanup: the temporary keychain was deleted")
    check(after.replace("keychain absent\n", "") == open(os.path.join(E, "keychain-before.txt")).read(),
          "cleanup: the keychain search list is as before")
    finish()
    sys.exit(0)

E, PRIV = sys.argv[1], sys.argv[2]
canary = {name: open(os.path.join(PRIV, f"canary-{name}")).read().strip() for name in ("bearer", "header", "basic", "query")}
forms = {f"{name}/{kind}": value for name, raw in canary.items() for kind, value in
         (("raw", raw), ("base64", base64.b64encode(raw.encode()).decode()), ("hex", raw.encode().hex()))}
r = json.load(open(os.path.join(E, "results.json")))
audit = [json.loads(line) for line in open(os.path.join(E, "audit.jsonl")) if line.strip()]
capture = [json.loads(line) for line in open(os.path.join(E, "upstream-capture.jsonl")) if line.strip()]
requests = [c for c in capture if "method" in c]
stderr = open(os.path.join(E, "broker.stderr")).read()


def code(x):
    j = x.get("json")
    return (j.get("error") or {}).get("code") if isinstance(j, dict) and isinstance(j.get("error"), dict) else None


def show(x):
    return f"status={x.get('status')} code={code(x)} ms={x.get('ms')} body={str(x.get('body'))[:160]!r}"


def lower_headers(c):
    return {k.lower(): v for k, v in c["headers"].items()}


def captured(marker):
    return [c for c in requests if marker in c.get("body", "") or marker in c.get("path", "")]


# --- AC1 --------------------------------------------------------------------
reload_ = r["reload_initial"]
check(sorted(reload_.get("policies", [])) == ["p-basic", "p-bearer", "p-header", "p-query"],
      "AC1 exactly the four good policies load", str(reload_.get("policies")))
expect = {"bad-mode": "mode must be 0600", "bad-unknown": "unknown field proxy",
          "bad-header": "authorization can never be listed", "bad-origin": "https, or http for a loopback host",
          "bad-pin": "64 lowercase hex", "bad-name": "does not match", "bad-template": "bad parameter",
          "bad-limits": "perVM.concurrency", "bad-link": "not a regular file"}
errors = " | ".join(reload_.get("errors", []))
for name, reason in expect.items():
    check(f"{name}: " in errors and reason in errors.split(f"{name}: ", 1)[1].split(" | ")[0],
          f"AC1 {name} refused with a reason ({reason})", errors[:400])
check(all(f"policy not loaded: {name}" in stderr for name in expect), "AC1 startup logs each refused policy")
check(r["attach_unknown_policy"].get("code") == "unknown_policy", "AC1 attach with an unknown policy is refused")
check(r["attach_loosen"].get("code") == "bad_limits", "AC1 grant limits that loosen the policy are refused",
      str(r["attach_loosen"]))
check(r["attach_duplicate"].get("code") == "already_attached", "AC1 a second attach of the same run is refused")
env = (r["attach_a"].get("environment") or {}).get("openai", {})
check(r["attach_a"].get("ok") and env.get("OPENAI_BASE_URL") == "http://openai.broker.koala.internal/v1",
      "AC1 attach returns the grant's guest environment", str(r["attach_a"]))

# --- AC2 --------------------------------------------------------------------
a = r["a_chat"]
check(a.get("status") == 200 and a["json"]["choices"][0]["message"]["content"] == "echo:m-normal-7f3a",
      "AC2 an allowed request reaches the upstream and returns", show(a))
check(set(a["headers"]) <= {"content-type", "x-request-id", "transfer-encoding", "content-length", "connection"},
      "AC2 the guest gets only allowlisted response headers", str(a["headers"]))
upstream_a = captured("m-normal-7f3a")
h = lower_headers(upstream_a[0]) if upstream_a else {}
check(len(upstream_a) == 1 and h.get("authorization") == "Bearer " + canary["bearer"] and h.get("x-trace") == "trace-ok-55"
      and not ({"cookie", "x-forwarded-for", "x-koala-vm"} & set(h)) and "guest-forged" not in json.dumps(upstream_a),
      "AC2 the upstream sees the broker's credential and allowlisted headers only, never the guest's auth or routing headers",
      str(sorted(h)))
check(r["a_models"].get("status") == 200 and r["a_pulls"].get("status") == 200
      and any(c["path"] == "/repos/acme/app/pulls?page=2" for c in requests), "AC2 GET rules, template parameters and queries work")
refused = {"path_dotdot": (400, "bad_target"), "path_double": (400, "bad_target"), "path_enc_slash": (400, "bad_target"),
           "path_enc_dot": (400, "bad_target"), "path_backslash": (400, "bad_target"), "path_other": (403, "not_allowed"),
           "method_other": (403, "not_allowed"), "param_other": (403, "not_allowed"),
           "query_other": (403, "query_not_allowed"), "query_models": (403, "query_not_allowed"),
           "path_nonascii": (400, "bad_target"), "model_other": (403, "field_not_allowed"),
           "model_duplicate": (400, "duplicate_field"), "content_type": (415, "content_type"),
           "chunked_request": (411, "length_required"), "no_length": (411, "length_required"),
           "body_too_large": (413, "too_large"), "header_flood": (431, "headers_too_large")}
for name, (status, err) in refused.items():
    check(r[name].get("status") == status and code(r[name]) == err, f"AC2 {name} -> {status} {err}", show(r[name]))
leaked = [c for c in requests if any(s in c["path"] for s in ("..", "//", "%2", "admin", "evil", "state=all", "x=1"))
          or "model-b" in c.get("body", "")]
check(not leaked, "AC2 no refused request reached the upstream", str(leaked[:1]))
wrong = r["wrong_grant_b_uses_openai"]
check(wrong.get("status") is None and any(x.get("event") == "channel_message_refused" and x["vm"] == "vm-b"
                                          and x["reason"] == "unknown_grant" for x in audit),
      "AC2 a VM cannot use a grant it was not attached with (identity comes from the channel)", show(wrong))
check(r["redirect"].get("status") == 502 and code(r["redirect"]) == "upstream_redirect"
      and len([c for c in requests if c.get("fixture") == "redirect"]) == 1, "AC2 redirects are never followed", show(r["redirect"]))
check(r["error500"].get("status") == 500 and "upstream boom" in r["error500"].get("body", ""),
      "AC2 upstream errors pass through (scanned)", show(r["error500"]))
attributed = [x for x in audit if x.get("event") == "request"]
check(attributed and all(x["vm"] in ("vm-a", "vm-b") for x in attributed)
      and {x["grant"] for x in attributed if x["vm"] == "vm-b"} <= {"anthropic", "rate"},
      "AC2 audit identity comes from the attached channel")

# --- AC3 --------------------------------------------------------------------
def only(c, scheme):
    hl = lower_headers(c)
    if scheme == "header":
        return hl.get("x-api-key") == canary["header"] and "authorization" not in hl
    if scheme == "basic":
        return hl.get("authorization") == "Basic " + base64.b64encode(canary["basic"].encode()).decode()
    if scheme == "query":
        return c["path"].endswith("key=" + canary["query"]) and "authorization" not in hl and "x-api-key" not in hl
    return hl.get("authorization") == "Bearer " + canary["bearer"]


check(r["a_header_scheme"].get("status") == 200 and all(only(c, "header") for c in captured("m-header")),
      "AC3 header scheme: the credential only as x-api-key")
basic = [c for c in requests if lower_headers(c).get("authorization", "").startswith("Basic ")]
check(r["a_basic_scheme"].get("status") == 200 and basic and all(only(c, "basic") for c in basic),
      "AC3 basic scheme: the credential only as Basic auth")
query = [c for c in requests if "key=" in c["path"]]
check(r["a_query_scheme"].get("status") == 200 and query and all(only(c, "query") for c in query),
      "AC3 query scheme: the credential only as the key parameter")
for fixture in ["reflect", "reflect-b64", "reflect-hex", "reflect-401", "reflect-header-allowed"]:
    x = r["echo_" + fixture]
    check(x.get("status") == 502 and code(x) == "credential_reflected", f"AC3 echo {fixture} is refused", show(x))
x = r["echo_anthropic"]
check(x.get("status") == 502 and code(x) == "credential_reflected", "AC3 echo of a header-scheme credential is refused", show(x))
x = r["echo_sse-split"]
check(x.get("status") == 200 and "event: error" in x["body"] and "credential_reflected" in x["body"] and x.get("complete"),
      "AC3 an echo split across SSE chunks ends the stream with an error event", show(x))
x = r["echo_reflect-header-dropped"]
check(x.get("status") == 200 and x["json"] == {"content": "header only"}
      and not ({"x-echo", "set-cookie", "www-authenticate"} & set(x["headers"])),
      "AC3 echoes in non-allowlisted headers are stripped", show(x))
stray = []
for c in capture:
    rest = dict(c)
    if "headers" in rest:
        rest["headers"] = {k: v for k, v in rest["headers"].items() if k.lower() not in ("authorization", "x-api-key")}
    if "path" in rest:
        rest["path"] = rest["path"].split("key=")[0]
    blob = json.dumps(rest)
    stray += [k for k, f in forms.items() if f in blob]
check(requests and not stray, "AC3 in the upstream capture, credentials appear only in their scheme's place", str(stray[:3]))
hits, scanned = [], 0
for base, _, files in os.walk(E):
    for name in files:
        if name.startswith("upstream-capture") or name == "validation.txt":
            continue
        path = os.path.join(base, name)
        data = open(path, "rb").read()
        scanned += 1
        hits += [(os.path.relpath(path, E), k) for k, f in forms.items() if f.encode() in data]
check(scanned >= 15 and not hits, f"AC3 no credential form in {scanned} other evidence files (incl. guest bytes, audit, stderr)",
      str(hits[:5]))
ps = open(os.path.join(E, "broker-ps-env.txt")).read()
check("koala-broker" in ps and "HOME=" in ps and not any(f in ps for f in forms.values()),
      "AC3 broker argv/environment hold no credential", ps[:200])
linkage = open(os.path.join(E, "broker-linkage.txt")).read().split("\n", 1)[1]
check("Koala" not in linkage, "AC3 koala-broker links no other Koala library")
check(open(os.path.join(E, "keychain-during.txt")).read() == open(os.path.join(E, "keychain-before.txt")).read(),
      "AC3 the test keychain never joined the search list")

# --- AC4 --------------------------------------------------------------------
s = r["sse"]
check(s.get("status") == 200 and s["headerValues"].get("content-type", "").startswith("text/event-stream")
      and s["body"].count('data: {"i":') == 10 and "[DONE]" in s["body"] and s.get("complete"),
      "AC4 an SSE response relays completely", show(s))
check(s.get("firstBodyMs") is not None and s["firstBodyMs"] < 1000 and s["ms"] >= 1800 and len(s["chunks"]) >= 5,
      "AC4 events arrive incrementally (first event long before the end)",
      f"first={s.get('firstBodyMs')} total={s.get('ms')} chunks={len(s.get('chunks', []))}")
for name, outcome, low, high in [("idle", "upstream_idle", 1500, 4500), ("drip", "upstream_timeout", 4000, 7500)]:
    x = r[name]
    check(x.get("status") == 200 and outcome in x["body"] and "event: error" in x["body"] and low <= x["ms"] <= high,
          f"AC4 {name} stream cut with {outcome} in {low}-{high} ms", show(x))
x = r["oversize"]
check("response_too_large" in x.get("bodyTail", "") and x["bodyBytes"] <= 1.2 * 1024 * 1024, "AC4 an oversized stream is cut at responseMiB",
      f"bytes={x.get('bodyBytes')} {show(x)}")
outcomes = {x.get("outcome") for x in audit}
check({"upstream_idle", "upstream_timeout", "response_too_large", "credential_reflected"} <= outcomes,
      "AC4 cut-offs are audited", str(sorted(o for o in outcomes if o)))

# --- AC5 --------------------------------------------------------------------
rate = r["rate_b"]
check([x.get("status") for x in rate[:5]] == [200] * 5 and all(code(x) == "rate_limited" for x in rate[5:])
      and r["rate_a_unaffected"].get("status") == 200, "AC5 the rate limit is per run and grant",
      str([(x.get("status"), code(x)) for x in rate]))
conc = r["concurrency_a"]
check(sum(x.get("status") == 200 for x in conc) == 2 and sum(code(x) == "busy" for x in conc) == 4,
      "AC5 the grant's concurrency (2) holds", str([(x.get("status"), code(x)) for x in conc]))
flood = r["flood_a"]
check({x.get("status") for x in flood} <= {200, 429} and 1 <= sum(x.get("status") == 200 for x in flood) <= 8
      and sum(x.get("status") == 429 for x in flood) >= 40, "AC5 a 60-connection flood is bounded",
      str(sorted({(x.get('status'), code(x)) for x in flood}, key=str)))
check(r["b_during_flood"].get("status") == 200 and r["b_during_flood"]["ms"] < 1500, "AC5 another VM is unaffected by the flood",
      show(r["b_during_flood"]))
d = r["disable_stream"]
check(r["disable_reply"].get("cancelled", 0) >= 1 and "policy_disabled" in d.get("bodyTail", "") and d["afterDisableMs"] < 2000,
      "AC5 disable cancels an in-flight stream within 2 s", show(d) + f" after={d.get('afterDisableMs')}")
check(r["while_disabled"].get("status") == 503 and code(r["while_disabled"]) == "policy_disabled"
      and r["other_policy_while_disabled"].get("status") == 200 and r["after_enable"].get("status") == 200,
      "AC5 a disabled policy refuses, others keep working, enable restores")
check(r["reload_changed"].get("cancelled", 0) >= 1 and "policy_changed" in r["reload_stream"].get("bodyTail", ""),
      "AC5 reload of a changed policy cancels its in-flight stream", str(r["reload_changed"]))
names = {(x["vm"], x["run"]) for x in r["status"].get("runs", [])}
check({("vm-a", "run-a1"), ("vm-b", "run-b1")} <= names, "AC5 status lists attached runs (metadata only)", str(names))
dd = r["detach_stream"]
check(r["detach_reply"].get("cancelled", 0) >= 1 and "revoked" in dd.get("bodyTail", "") and dd["afterDetachMs"] < 2000,
      "AC5 detach cancels the run's stream within 2 s", show(dd) + f" after={dd.get('afterDetachMs')}")
check(r["b_after_detach"].get("status") is None, "AC5 a detached run gets no service", show(r["b_after_detach"]))
remaining = {(x["vm"], x["run"]) for x in r["status_after_close"].get("runs", [])}
check(("vm-a", "run-a1") not in remaining, "AC5 closing the channel (koala-net gone) detaches the run", str(remaining))
check(r["exitAfterControlClose"] == 0, "AC5 the broker exits when the manager's control socket closes",
      str(r["exitAfterControlClose"]))
allowed = {"t", "event", "vm", "run", "grant", "policy", "method", "rule", "status", "outcome", "requestBytes",
           "responseBytes", "upstreamMs", "totalMs", "reason", "cancelled", "remaining", "drainMs", "grants",
           "policies", "changed", "errors", "failed"}  # B01A2b2: the failed policies' names
raw_audit = open(os.path.join(E, "audit.jsonl")).read()
check(all(set(x) <= allowed for x in audit) and not any(s in raw_audit for s in
      ("m-normal-7f3a", "trace-ok-55", "model-a", "acme", "page=2", "guest-forged", "fixture")),
      "AC5 the audit is metadata only (no bodies, header or query values)", str({k for x in audit for k in x} - allowed))
check(not any(s in stderr for s in ("m-normal", "model-a", "trace-ok")), "AC5 broker stderr carries no content")
# B01F2: the refusals the broker keeps for `koala policy suggest`.
kept = ((r.get("refusals_bearer") or {}).get("policies") or {}).get("p-bearer", {}).get("refusals", [])
shapes = {(x.get("method"), x.get("path"), tuple(x.get("query", [])), x.get("code"), x.get("value")) for x in kept}
expected = {("POST", "/v1/admin", (), "not_allowed", None), ("DELETE", "/v1/models", (), "not_allowed", None),
            ("GET", "/repos/evil/app/pulls", (), "not_allowed", None),
            ("GET", "/repos/acme/app/pulls", ("state",), "query_not_allowed", None),
            ("GET", "/v1/models", ("x",), "query_not_allowed", None),
            ("POST", "/v1/chat/completions", (), "field_not_allowed", "model-b")}
check(expected <= shapes, "B01F2 refusals kept: unknown path, other method, parameter, query names, pinned field value",
      str(sorted(map(str, shapes - expected)) or sorted(map(str, expected - shapes))))
raw_kept = json.dumps(r.get("refusals_all"))
check(all(x.get("code") in ("not_allowed", "query_not_allowed", "field_not_allowed") for x in kept)
      and not any(s in raw_kept for s in ("..", "//", "%2", "\\\\", "\\u00e9", "state=all", "x=1", "m-normal",
                                          "rate_limited", "busy")),
      "B01F2 never kept: malformed paths, query values, other body content, rate refusals", raw_kept[:300])
check(all(set(x) <= {"method", "path", "query", "code", "count", "firstSeen", "lastSeen", "field", "value"} for x in kept)
      and all(x.get("count", 0) >= 1 for x in kept), "B01F2 each refusal is metadata and a count")

rows = [line.split() for line in open(os.path.join(E, "resources.tsv")) if len(line.split()) == 4]
rss = [int(x[1]) for x in rows if x[1].isdigit()]
fds = [int(x[2]) for x in rows if x[2].isdigit()]
thr = [int(x[3]) for x in rows if x[3].isdigit()]
check(rows and max(rss) < 128 * 1024 and max(fds) < 300 and max(thr) < 200, "AC5 broker RSS, FDs and threads stay bounded",
      f"samples={len(rows)} rss_kib={max(rss, default=0)} fds={max(fds, default=0)} threads={max(thr, default=0)}")
finish()
