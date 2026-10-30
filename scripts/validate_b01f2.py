#!/usr/bin/env python3
"""B01F2: validates test-b01f2.sh's evidence. One PASS/FAIL line per check,
then a RESULT line."""
import json
import os
import sys

E = sys.argv[1]
passed = failed = 0


def check(cond, label, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS {label}")
    else:
        failed += 1
        print(f"FAIL {label}" + (f": {detail}" if detail else ""))


def read(*parts):
    path = os.path.join(E, *parts)
    return open(path, encoding="utf-8", errors="replace").read() if os.path.exists(path) else ""


def cli(name):
    return read("cli", name + ".exit").strip(), read("cli", name + ".out"), read("cli", name + ".err")


def guest(name):
    return read("guest", name + ".out") + read("guest", name + ".err")


def ok(name):
    return cli(name)[0] == "0"


def allowed(name):
    text = guest(name)
    return "exit=0" in text and ("echo:" in text or '"data"' in text)


def refused(name):
    text = guest(name)
    return "403" in text and "exit=0" not in text


check(ok("policy-add") and ok("create") and ok("start"), "the strict policy is added, and the VM created and started",
      read("cli", "start.err")[-300:])
check(cli("suggest-empty")[1].startswith("No refused requests for b01f2-strict since "),
      "before any request: no refused requests, and since when", cli("suggest-empty")[1])

# Before: only the allowed request passes.
check(allowed("before-chat-a"), "the policy's own request is allowed", guest("before-chat-a")[-200:])
for name in ("embeddings", "embeddings-2", "models-limit", "chat-b", "item-1234", "item-5678"):
    check(refused("before-" + name), f"before: {name} is refused (403)", guest("before-" + name)[-200:])

# The broker kept them; the API shows them without content.
api = json.loads(read("refusals-api.json") or "{}")
paths = {(x["method"], x["path"], tuple(x["query"]), x.get("value")) for x in api.get("refusals", [])}
check(api.get("running") is True and api.get("since") and paths == {
    ("POST", "/v1/embeddings", (), None), ("GET", "/v1/models", ("limit",), None),
    ("POST", "/v1/chat/completions", (), "model-b"), ("GET", "/v1/items/1234", (), None),
    ("GET", "/v1/items/5678", (), None)}, "the refusals route: method, path, query names, the pinned value", str(paths))
raw = read("refusals-api.json")
check(not any(s in raw for s in ("secret-body-text", "limit=5", "=5", "m-b01f2")),
      "the refusals hold no body text and no query values")

# --json and the list (not in a terminal: nothing changes).
data = json.loads(cli("suggest-json")[1] or "{}")
changes = [s["change"] for s in data.get("suggestions", [])]
check(sorted(changes) == sorted(["add rule GET /v1/items/{id}", "allow model model-b", "add rule GET /v1/models?limit",
                                 "add rule POST /v1/embeddings"]) and all(s["applicable"] for s in data["suggestions"]),
      "four suggestions, each the smallest change", str(changes))
by = {s["change"]: s for s in data.get("suggestions", [])}
check(by.get("add rule GET /v1/items/{id}", {}).get("count") == 2
      and len(by.get("add rule GET /v1/items/{id}", {}).get("requests", [])) == 2
      and by.get("add rule POST /v1/embeddings", {}).get("count") == 2,
      "two item IDs are one suggestion; repeated requests are counted", json.dumps(by)[:300])
listed = cli("suggest-list")[1]
check(listed.startswith("Refused by b01f2-strict since ") and "#  REQUEST" in listed
      and "Nothing was changed. To choose, run it in a terminal: koala policy suggest b01f2-strict" in listed,
      "not in a terminal: the table, and nothing changed", listed)
before = json.loads(read("policy-before.json"))
check(json.loads(read("policy-after-list.json") or "{}") == before, "the stored policy is unchanged by listing")

# In a terminal: three yes, one no.
tty = read("cli", "suggest-tty.out")
check(read("cli", "suggest-tty.exit").strip() == "0" and "policy b01f2-strict updated: 3 changes" in tty,
      "in a terminal: three approved changes applied", tty[-600:])
check(tty.count("now allowed by rule") == 4 and "allow model model-b? [y/N]" in tty,
      "each approved request is tested again; the model was asked and declined", tty[-600:])
after = json.loads(read("policy-after.json") or "{}")
rules = {(r["method"], r["path"], tuple(r.get("query", []))) for r in after.get("rules", [])}
check(rules == {("POST", "/v1/chat/completions", ()), ("POST", "/v1/embeddings", ()), ("GET", "/v1/models", ("limit",)),
                ("GET", "/v1/items/{id}", ())} and after.get("body", {}).get("fieldAllow") == {"model": ["model-a"]},
      "the policy gained exactly the three approved rules", json.dumps(after.get("rules")))
check({k: v for k, v in after.items() if k != "rules"} == {k: v for k, v in before.items() if k != "rules"},
      "everything else in the policy is as it was")

# After: the approved requests pass at once (no VM restart); the declined one doesn't.
for name in ("chat-a", "embeddings", "models-limit", "item-1234", "item-5678"):
    check(allowed("after-" + name), f"after: {name} is allowed", guest("after-" + name)[-200:])
check(refused("after-chat-b"), "after: the declined model is still refused", guest("after-chat-b")[-200:])
remaining = cli("suggest-after")[1]
check("allow model model-b" in remaining and "embeddings" not in remaining and "items" not in remaining,
      "suggest then offers only what is still refused", remaining)
check(ok("test-embeddings") and "allowed by b01f2-strict" in cli("test-embeddings")[1], "policy test agrees")
check(read("broker", "pid-before.txt").strip() and read("broker", "pid-before.txt") == read("broker", "pid-after.txt"),
      "one broker throughout: no restart was needed")

# The audit is as before: metadata, no request paths or content.
audit = read("broker", "audit.jsonl")
check(audit and not any(s in audit for s in ("secret-body-text", "1234", "5678", "limit=5", "model-b")),
      "the audit holds no refused paths, query values or body content")
widths = [line for name in ("suggest-list", "suggest-after", "suggest-empty") for line in cli(name)[1].splitlines()]
widths += tty.replace("\r", "").splitlines()
check(all(len(line) <= 100 for line in widths), "every line within 100 columns",
      str(max((len(x) for x in widths), default=0)))
check(ok("stop") and ok("rm"), "the VM stops and is removed")
check(not read("strays-after.txt").strip(), "no worker or network helper left running", read("strays-after.txt"))

print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed}/{passed + failed})")
sys.exit(1 if failed else 0)
