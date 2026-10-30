#!/usr/bin/env python3
"""L15B: validates test-b01f2-linux.sh's evidence (#245, part 1): B01F2's
refusals across the broker's planned restart on Linux, and gone after an
unplanned exit. One PASS/FAIL line per check, then a RESULT line."""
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


def ok(name):
    return cli(name)[0] == "0"


def guest(name):
    return read("guest", name + ".out") + read("guest", name + ".err")


def allowed(name):
    text = guest(name)
    return "exit=0" in text and "echo:" in text


def refused(name):
    text = guest(name)
    return "403" in text and "exit=0" not in text


def api(name):
    try:
        return json.loads(read("api", name + ".json") or "{}")
    except json.JSONDecodeError:
        return {}


def rows(view):
    """Each refusal's key and what a restart must keep: count and first seen."""
    return {(r["method"], r["path"], tuple(r["query"]), r.get("value"), r["code"]): (r["count"], r["firstSeen"])
            for r in view.get("refusals", [])}


check(read("install.exit").strip() == "0", "koala system install", read("install.log")[-300:])
check(ok("policy-add") and ok("create") and ok("start"), "the strict policy is added, and the VM created and started",
      (cli("policy-add")[2] + cli("start")[2])[-300:])

# Before the restart.
check(allowed("before-chat-a"), "the policy's own request is allowed", guest("before-chat-a")[-200:])
for name in ("embeddings", "embeddings-2", "models-limit", "chat-b", "item-1234"):
    check(refused("before-" + name), f"before: {name} is refused (403)", guest("before-" + name)[-200:])
before = api("refusals-before")
expected = {("POST", "/v1/embeddings", (), None, "not_allowed"), ("GET", "/v1/models", ("limit",), None, "not_allowed"),
            ("POST", "/v1/chat/completions", (), "model-b", "field_not_allowed"),
            ("GET", "/v1/items/1234", (), None, "not_allowed")}
check(before.get("running") is True and before.get("since") and set(rows(before)) == expected
      and rows(before).get(("POST", "/v1/embeddings", (), None, "not_allowed"), (0,))[0] == 2,
      "the broker kept the refusals (the embeddings twice)", json.dumps(before)[:400])
suggest = json.loads(cli("suggest-before")[1] or "{}")
check(ok("suggest-before") and len(suggest.get("suggestions", [])) == 4, "policy suggest offers four changes",
      cli("suggest-before")[1][:300] + cli("suggest-before")[2][-200:])

# The planned restart.
pid_before = read("broker", "pid-before.txt").strip()
pid_planned = read("broker", "pid-planned.txt").strip()
check(ok("policy-add-second"), "the second policy, on a new port, is added", cli("policy-add-second")[2][-300:])
check(pid_before and pid_planned and pid_before != pid_planned,
      "a policy on a new port restarts the broker (its PID changed)", f"{pid_before} -> {pid_planned}")
planned = api("refusals-planned")
check(planned.get("running") is True and rows(planned) == rows(before),
      "after the planned restart: the same refusals, counts and first-seen times",
      f"before {rows(before)} after {rows(planned)}")
check(planned.get("since") == before.get("since"), "the same since time",
      f"{before.get('since')} -> {planned.get('since')}")
def order(view):
    return [(r["method"], r["path"], tuple(r["query"]), r.get("value"), r["code"]) for r in view.get("refusals", [])]


# The times carry milliseconds, so refusals from the same second keep their
# order through the hand-over (#244's fix for the first run's finding).
times = [r[t] for r in before.get("refusals", []) for t in ("firstSeen", "lastSeen")] + [before.get("since") or ""]
check(times and all("." in t for t in times), "the times are written with milliseconds", str(times[:3]))
check(order(planned) == order(before), "the refusals are listed in the same order", f"{order(before)} -> {order(planned)}")
suggest_planned = json.loads(cli("suggest-planned")[1] or "{}")
check(suggest_planned.get("suggestions") == suggest.get("suggestions"),
      "policy suggest offers the same changes, in the same order (counts and requests included)",
      json.dumps(suggest_planned)[:400])
check(cli("suggest-planned-text")[1].startswith("Refused by b01f2-strict since ")
      and "(kept in the broker's memory)" in cli("suggest-planned-text")[1].splitlines()[0],
      "the text form lists them, under the new header", cli("suggest-planned-text")[1][:300])
check(allowed("planned-chat-a"), "the VM's grant is served by the new broker (re-attached)",
      guest("planned-chat-a")[-200:])
check(refused("planned-item-1234"), "a refusal after the restart is still refused", guest("planned-item-1234")[-200:])
again = rows(api("refusals-planned-2"))
key = ("GET", "/v1/items/1234", (), None, "not_allowed")
check(again.get(key, (0,))[0] == rows(before).get(key, (0,))[0] + 1,
      "the new broker counts on from the restored count", f"{rows(before).get(key)} -> {again.get(key)}")

# The unplanned exit, for comparison.
killed = api("refusals-killed-2")
pid_killed = read("broker", "pid-killed.txt").strip()
check(pid_killed and pid_killed != pid_planned, "after a kill, a new broker runs", f"{pid_planned} -> {pid_killed}")
check(killed.get("running") is True and not (set(rows(killed)) & expected),
      "after the kill: the earlier refusals are gone (memory only)", json.dumps(killed)[:400])
check(allowed("killed-chat-a"), "the VM's grant is served after the kill", guest("killed-chat-a")[-200:])

# Content and the end.
raw = "".join(read("api", n + ".json") for n in ("refusals-before", "refusals-planned", "refusals-planned-2"))
check(not any(s in raw for s in ("secret-body-text", "limit=5", "m-b01f2")),
      "the refusals hold no body text and no query values")
check(ok("stop") and ok("rm"), "the VM stops and is removed")
check(not read("strays-after.txt").strip(), "no worker or hypervisor left running", read("strays-after.txt"))

print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
