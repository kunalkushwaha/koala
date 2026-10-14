#!/usr/bin/env python3
"""D07b: the agent's guardrails (xagent.guard), case by case, including cases
the site run doesn't make: `me` unset, a damaged line in posted.jsonl,
yesterday's replies, the length boundary. Runs in the VM, where Playwright is
installed (xagent imports it). Test-only.

  python3 guard_test.py XAGENT"""
import datetime
import importlib.util
import json
import os
import sys
import tempfile

XAGENT = sys.argv[1]
DIR = tempfile.mkdtemp()
CONFIG = os.path.join(DIR, "config.json")
sys.argv = [XAGENT, CONFIG]  # xagent reads its config's path at import
spec = importlib.util.spec_from_file_location("xagent", XAGENT)
x = importlib.util.module_from_spec(spec)
spec.loader.exec_module(x)

NOW = datetime.datetime.now(datetime.timezone.utc)
TODAY, YESTERDAY = NOW.isoformat(), (NOW - datetime.timedelta(days=1)).isoformat()
results = []


def setup(posted=(), torn=False, stop=False, **config):
    rules = {"perDay": 3, "perAuthorPerDay": 1, "maxLength": 20, **config.pop("replies", {})}
    json.dump({"me": "@Koala_Agent", **config, "replies": rules}, open(CONFIG, "w"))
    with open(os.path.join(DIR, "posted.jsonl"), "w") as f:
        for post_id, author, at in posted:
            f.write(json.dumps({"postId": post_id, "author": author, "text": "t", "epoch": 0, "at": at}) + "\n")
        if torn:
            f.write('{"postId": "9')  # a write cut short
    stop_file = os.path.join(DIR, "STOP")
    if stop:
        open(stop_file, "w").close()
    elif os.path.exists(stop_file):
        os.remove(stop_file)
    return x.load_config()


def case(name, config, post, text, expect):
    """expect: None (allowed) or a phrase the reason must contain."""
    reason = x.guard(config, {"id": post[0], "author": post[1]}, text)
    ok = reason is None if expect is None else (reason is not None and expect in reason)
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'} {name}: {reason!r}")


three = [("1", "a", TODAY), ("2", "b", TODAY), ("3", "c", TODAY)]
case("allowed", setup(), ("10", "zed"), "hello", None)
case("`me` unset: nothing is posted", setup(me=""), ("10", "zed"), "hello", "`me`")
case("own post, any case, `me` with @", setup(), ("10", "KOALA_AGENT"), "hello", "my own post")
case("the daily limit", setup(three), ("10", "zed"), "hello", "daily limit (3)")
case("the daily limit, with a damaged line", setup(three, torn=True), ("10", "zed"), "hello", "daily limit (3)")
case("per author, with a damaged line", setup([("1", "Alice", TODAY)], torn=True), ("10", "alice"), "hi", "@alice today")
case("yesterday's replies don't count today", setup([(i, a, YESTERDAY) for i, a, _ in three]), ("10", "a"), "hi", None)
case("never twice to a post, even a day later", setup([("10", "zed", YESTERDAY)]), ("10", "zed"), "hi", "already replied to this post")
case("maxLength exactly", setup(), ("10", "zed"), "x" * 20, None)
case("maxLength + 1: refused, not cut", setup(), ("10", "zed"), "x" * 21, "too long (21 > 20)")
case("empty text", setup(), ("10", "zed"), "", "empty")
case("replies off", setup(replies={"enabled": False}), ("10", "zed"), "hi", "replies are off")
case("the stop file", setup(stop=True), ("10", "zed"), "hi", "stopping")
case("dry run: the limits don't hold drafts back", setup(three, replies={"dryRun": True}), ("10", "a"), "hi", None)
case("dry run: still never its own post", setup(replies={"dryRun": True}), ("10", "koala_agent"), "hi", "my own post")
print(f"RESULT: {'PASS' if all(results) else 'FAIL'} ({sum(results)}/{len(results)})")
