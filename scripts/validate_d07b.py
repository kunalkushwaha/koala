#!/usr/bin/env python3
"""D07b validator (see test-d07b.sh).

  CANARY_FILE=... validate_d07b.py scan EVIDENCE ROOTS RT PS_FILE > canary-scan.json
  validate_d07b.py check EVIDENCE

`scan` looks for the model's key (raw, base64, hex) in every file of the
evidence, the roots and the VM's state, and in host ps; the stand-in model
records only whether the key matched. `check` asserts D07b's acceptance
criteria from mini-X's own record, the agent's files and the start log."""
import base64
import json
import os
import sys
import time

mode, E = sys.argv[1], sys.argv[2]


def scan():
    roots, rt, ps_file = sys.argv[3:6]
    key = open(os.environ["CANARY_FILE"]).read().strip().encode()
    forms = {"raw": key, "base64": base64.b64encode(key), "hex": key.hex().encode()}
    overlap = max(len(f) for f in forms.values())
    hits, files = [], 0
    for base in (E, roots, rt, ps_file):
        paths = [base] if os.path.isfile(base) else [os.path.join(d, n) for d, _, ns in os.walk(base) for n in ns]
        for path in paths:
            if os.path.islink(path):
                continue
            try:
                with open(path, "rb") as handle:
                    tail = b""
                    while chunk := handle.read(8 << 20):
                        window = tail + chunk
                        hits.extend({"file": os.path.relpath(path, os.path.dirname(base)), "form": n}
                                    for n, f in forms.items() if f in window)
                        tail = window[-overlap:]
                files += 1
            except OSError:
                continue
    json.dump({"scannedFiles": files, "hits": [dict(t) for t in {tuple(sorted(h.items())) for h in hits}]}, sys.stdout)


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


def lines(*parts):
    out = []
    for line in read(*parts).splitlines():
        try:
            out.append(json.loads(line))
        except ValueError:
            pass
    return out


def epoch(phase):
    return int(read(f"phase-{phase}.epoch").strip() or 0)


ME = "koala_agent"
minix = lines("minix-capture.jsonl")
replies = [r for r in minix if r.get("path") == "/api/reply"]
tweets = lines("agent", "tweets.jsonl")
everything_posted = lines("agent", "posted.jsonl")
posted = [p for p in everything_posted if p.get("kind", "reply") == "reply"]
own_posts = [p for p in everything_posted if p.get("kind") == "post"]
unconfirmed = lines("agent", "unconfirmed.jsonl")
all_drafts = lines("agent", "drafts.jsonl")
drafts = [d for d in all_drafts if d.get("kind") != "post"]
post_drafts = [d for d in all_drafts if d.get("kind") == "post"]
site_posts = [r for r in minix if r.get("path") == "/api/post"]
APPROVED = "Approved: koala microVMs make browser agents easier to sandbox #koala"
log = read("agent", "agent.log")
start_log = read("guest", "start-log.out")
model = lines("broker", "model-capture.jsonl")
P = {n: epoch(n) for n in range(1, 8)}  # 4 dry run, 5 approve, 6 stop file

# --- Setup.
check(read("cases", "policy-create.exit").strip() == "0", "the model's policy (openai template) was created",
      read("cases", "policy-create.err")[-200:])
spec = json.loads(read("cases", "inspect-created.out") or "{}").get("spec", {})
grants = [(a.get("kind"), a.get("name")) for a in spec.get("network", {}).get("allow", [])]
check(("broker", "ai") in grants and ("host-service", None) in [(k, None) for k, _ in grants] and not spec.get("secrets"),
      "the VM: a broker grant for the model, a host-service grant for the site, no secrets", str(grants))
check(read("guest", "env.out").split() == ["OPENAI_API_KEY=koala-brokered", "OPENAI_BASE_URL=http://ai.broker.koala.internal/v1"],
      "the VM's environment has only the broker's placeholder and address", read("guest", "env.out"))

# --- The guardrails, case by case (guard_test.py in the VM).
check("RESULT: PASS" in read("guest", "guard-test.out"), "BAC2: the guardrails, case by case: "
      + (read("guest", "guard-test.out").strip().splitlines() or ["no output"])[-1], read("guest", "guard-test.err")[-300:])

# --- BAC1: signed out, it waits; signed in, it reads every post once.
check("signed out: waiting for sign-in" in log, "BAC1: signed out, the agent waited and said why")
check(not any(r.get("path") == "/api/reply" and r["at"] < P[2] for r in replies), "BAC1: nothing was posted before sign-in")
ids = [t["id"] for t in tweets]
check(sorted(ids) == sorted(set(ids)) and set(ids) >= {"1001", "1002", "1003", "1004", "1005", "1006", "1007"},
      "BAC1: tweets.jsonl holds every post, each once (1005 is in both home and search)", str(ids))

# --- BAC2: the guardrails.
live = [r for r in replies if P[2] <= r["at"] < P[3]]
targets = [r.get("inReplyTo") for r in live]
check(len(live) == 3, f"BAC2: with a daily limit of 3, exactly 3 replies ({len(live)})", str(targets))
check(len(set(targets)) == len(targets), "BAC2: never twice to one post")
authors = [p["author"] for p in posted]
check(len(set(authors)) == len(authors) and ME not in authors, "BAC2: never twice to an author, never to itself", str(authors))
check("1004" not in targets and "1006" not in targets and "1003" not in targets,
      "BAC2: not its own post, not the too-long answer, not the off-topic post", str(targets))
check("the reply is too long (400 > 240)" in log, "BAC2: the too-long answer was refused, with the reason")
check("already replied to @alice today" in log and "the daily limit (3) is reached" in log,
      "BAC2: the per-author and daily limits were applied, with reasons")
gaps = [b["at"] - a["at"] for a, b in zip(live, live[1:])]
check(gaps and all(g >= 5 for g in gaps), f"BAC2: at least 5 s between replies ({', '.join(f'{g:.1f}' for g in gaps)} s)")
check(all(r.get("signedIn") and r.get("user") == ME for r in live), "BAC2: every reply was made in the signed-in session")
check(sum(1 for r in replies if r.get("inReplyTo") == "1005") == 1 and [u["postId"] for u in unconfirmed] == ["1005"]
      and "1005 (@carol): Post was clicked, but the reply was not confirmed" in log,
      "BAC2: a reply the site didn't confirm in time (1005) counted as posted, and was never sent again",
      str([u.get("postId") for u in unconfirmed]))

# --- BAC3: typed, and recorded.
typed = [(len(r.get("text") or ""), r.get("inputEvents") or 0, r.get("composeMs") or 0) for r in live]
check(typed and all(events >= 0.9 * n and ms >= 25 * n for n, events, ms in typed),
      "BAC3: each reply was typed key by key (input events per character, at a human pace)", str(typed))
check(sorted((p["postId"], p["text"]) for p in posted) == sorted((r.get("inReplyTo"), r.get("text")) for r in replies),
      "BAC3: posted.jsonl matches what the site received over the whole run, exactly")

check("1007" in targets and "1003" not in targets,
      "BAC3: the reply to 1007 went to 1007, though its page shows 1003 (its thread) above it", str(targets))

# --- BAC4: a post that appears later is read.
late = next((t for t in tweets if t["id"] == "1008"), None)
first_read = min((t["readAt"] for t in tweets), default=0)
check(late is not None and late["readAt"] > first_read + 5, "BAC4: the post that appeared later was read in a later round")

# --- BAC5: stop and start.
check(not any(P[3] <= r["at"] < P[4] for r in replies), "BAC5: after stop and start, the day's limit held (nothing posted)")
starts = log.count(" start\n")
check(starts >= 2 and "signed out" not in log.split(" start\n", 2)[-1], "BAC5: the agent resumed on its own, still signed in",
      f"{starts} starts")
check("stop: agent stopped" in start_log or "stop: agent killed" in start_log,
      "BAC5: koala stop stopped the agent before the browser")
check("stop: Browser.close sent" in start_log, "BAC5: then closed the browser cleanly")

# --- BAC6: dry run, and the stop file.
check(not any(P[4] <= r["at"] < P[5] for r in replies), "BAC6: in dry run, nothing was posted")
check(sorted(d["postId"] for d in drafts) == ["1002", "1008"], "BAC6: the drafts are the two posts held back by the limits",
      str([d["postId"] for d in drafts]))
after_stop = start_log.split("agent: exited")[-1] if "agent: exited" in start_log else ""
check("stop file" in log and "agent: exited" in start_log and "agent: started" not in after_stop.split("stop: SIGTERM")[0]
      and read("guest", "agent-running.out").strip() == "not running",
      "BAC6: with the stop file, the agent stopped and was not started again", read("guest", "agent-running.out"))

# --- BAC8 (D07c): original posts.
live_posts = [r for r in site_posts if P[2] <= r["at"] < P[3]]
check(len(live_posts) == 1 and live_posts[0].get("text") == APPROVED and live_posts[0].get("user") == ME,
      "BAC8: live, the approved text was posted once, as it is, in the signed-in session",
      str([(r.get("text"), r.get("user")) for r in site_posts]))
check(live_posts and (live_posts[0].get("inputEvents") or 0) >= 0.9 * len(APPROVED)
      and (live_posts[0].get("composeMs") or 0) >= 25 * len(APPROVED),
      "BAC8: it was typed key by key in X's new-post dialog",
      str([(r.get("inputEvents"), r.get("composeMs")) for r in live_posts]))
check(live_posts and (live_posts[0].get("suggestShown") or 0) >= 1,
      "BAC8: its closing hashtag opened suggestions over Post, as on X, and it still posted (Escape, then a text check)",
      str([r.get("suggestShown") for r in live_posts]))
check([p["text"] for p in own_posts] == [APPROVED], "BAC8: posted.jsonl records the post, once", str(own_posts)[:300])
check(not any(r["at"] >= P[3] for r in site_posts), "BAC8: no second post: the daily post limit held across stop and start")
compose_asks = [m for m in model if m.get("post") == "compose"]
check(len(post_drafts) == 1 and "(compose)" in post_drafts[0]["text"] and compose_asks
      and all(P[4] <= m["at"] < P[5] for m in compose_asks),
      "BAC8: in dryRun, the model's post is a draft (once); live, the model wasn't asked: the approved text was used",
      str([d.get("text") for d in post_drafts]) + f" asks at {[round(m['at'] - P[4]) for m in compose_asks]}")

# --- BAC9 (D07c, D07e): approve through x-agent.sh; X's ads never.
approved_window = [r for r in replies if P[5] <= r["at"] < P[6]]
APPROVED_REPLY = next((d["text"] for d in drafts if d["postId"] == "1008"), "?")
listing = read("cases", "drafts.out")
check(read("cases", "drafts.exit").strip() == "0" and "/status/1008" in listing and "/status/1002" in listing
      and "    post:  Fresh koala news, just posted" in listing and f"    draft: {APPROVED_REPLY}" in listing,
      "BAC9: x-agent.sh drafts lists each draft beside the post it answers", listing[:300])
check(read("cases", "approve.exit").strip() == "0" and "approved reply to @frank (1008)" in read("cases", "approve.out"),
      "BAC9: x-agent.sh approve took the drafts by number", read("cases", "approve.out")[:300] + read("cases", "approve.err")[-200:])
check([(r.get("inReplyTo"), r.get("text")) for r in approved_window] == [("1008", APPROVED_REPLY)],
      "BAC9: with approvals, exactly the approved draft was posted, to its post, as it is",
      str([(r.get("inReplyTo"), r.get("text")) for r in approved_window]))
check(approved_window and (approved_window[0].get("inputEvents") or 0) >= 0.9 * len(APPROVED_REPLY),
      "BAC9: typed key by key", str([r.get("inputEvents") for r in approved_window]))
check("no approved reply to 1002 (@alice): already replied to @alice today" in log,
      "BAC9: an approved reply the guard refuses (alice, answered today) is not posted, with the reason")
check(not any(P[5] <= m["at"] < P[6] for m in model), "BAC9: with approvals, the model wasn't asked",
      str([round(m["at"] - P[5]) for m in model if P[5] <= m["at"] < P[6]]))
check(not any(P[6] <= r["at"] for r in replies) and not any(P[3] <= r["at"] for r in site_posts),
      "BAC6: after the approvals, nothing more was posted")
check(all(read("cases", f"{c}.exit").strip() == "0" for c in ("up", "config-live", "config-dry", "logs", "stop-agent", "down")),
      "EAC2: every x-agent.sh command the harness ran succeeded (up, config, drafts, approve, logs, stop-agent, down --forget)",
      str({c: read("cases", f"{c}.exit").strip() for c in ("up", "config-live", "config-dry", "logs", "stop-agent", "down")}))
decisions = lines("agent", "decisions.jsonl")
check(not any(r.get("inReplyTo") == "9001" for r in replies) and not any(m.get("post") == "9001" for m in model)
      and any(d.get("id") == "9001" and d.get("outcome") == "an ad (no time)" for d in decisions),
      "BAC9: the ad (no time) was never sent to the model nor replied to", str([d for d in decisions if d.get("id") == "9001"]))

# --- BAC7: the key stays on the Mac.
check(model and all(m.get("keyOk") for m in model) and all(m.get("model") == "gpt-4.1-mini" for m in model),
      f"BAC7: every model request ({len(model)}) carried the key, added by the broker on the Mac")
scan_result = json.loads(read("canary-scan.json") or "{}")
check(scan_result.get("scannedFiles", 0) > 0 and scan_result.get("hits") == [],
      f"BAC7: no form of the key in {scan_result.get('scannedFiles', 0)} files (evidence, roots, VM state, host ps)",
      str(scan_result.get("hits"))[:300])
check(read("keychain-during.txt").strip() == "present" and read("keychain-after-rm.txt").strip() == "absent"
      and read("keychain-after.txt").strip() == "absent", "BAC7: the keychain item existed during the run and is gone")

# --- Teardown.
check(read("workers-final.txt").strip() == "", "no worker remains")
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
