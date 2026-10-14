#!/usr/bin/env python3
"""D07b: an agent that reads X (or a site with X's structure) in the VM's
browser and replies within guardrails.

  python3 xagent.py CONFIG

It attaches to the running Chromium over DevTools (127.0.0.1:9222), so it
uses the session you signed in with through the live view; it never types a
password. Each round it reads its sources, asks the model (through the
broker, $OPENAI_BASE_URL) whether and what to reply, checks the guardrails,
and replies by typing, as a person would. Everything it reads, posts or
drafts is appended to JSON-lines files beside CONFIG; agent.log says what it
did and why. A file named STOP beside CONFIG ends it; so does SIGTERM."""
import datetime
import json
import os
import random
import re
import signal
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from playwright.sync_api import sync_playwright

CONFIG_PATH = sys.argv[1]
DIR = os.path.dirname(os.path.abspath(CONFIG_PATH))
DEFAULTS = {
    "baseUrl": "https://x.com", "me": "", "sources": [{"kind": "home"}],
    "persona": "You help with market research. Reply briefly, helpfully and honestly, only when you have something useful to add.",
    "model": "gpt-4.1-mini",
    "replies": {"enabled": True, "dryRun": False, "perDay": 20, "minGapSeconds": 180, "jitterSeconds": 60,
                "maxLength": 240, "perAuthorPerDay": 1},
    "readEverySeconds": 300, "scrolls": 3, "typingDelayMs": [40, 140],
    "selectors": {"post": 'article[data-testid="tweet"]', "text": '[data-testid="tweetText"]',
                  "user": '[data-testid="User-Name"]', "statusLink": 'a[href*="/status/"]',
                  "reply": '[data-testid="reply"]', "composer": '[data-testid="tweetTextarea_0"]',
                  "send": '[data-testid="tweetButton"]', "signedOut": 'input[name="password"], a[href="/login"]'},
}
stopping = False


def on_term(*_):
    global stopping
    stopping = True


signal.signal(signal.SIGTERM, on_term)


def load_config():
    config = json.load(open(CONFIG_PATH))
    merged = {**DEFAULTS, **config}
    merged["replies"] = {**DEFAULTS["replies"], **config.get("replies", {})}
    merged["selectors"] = {**DEFAULTS["selectors"], **config.get("selectors", {})}
    return merged


def log(message):
    line = f"{datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')} {message}"
    with open(os.path.join(DIR, "agent.log"), "a") as f:
        f.write(line + "\n")


def append(name, record):
    with open(os.path.join(DIR, name), "a") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")


def records(name):
    """The file's records. A line that doesn't parse (a write cut short) is
    skipped, never the whole file: the limits are counted from these."""
    out = []
    try:
        with open(os.path.join(DIR, name)) as f:
            for line in f:
                try:
                    out.append(json.loads(line))
                except ValueError:
                    continue
    except OSError:
        pass
    return out


def stopped():
    return stopping or os.path.exists(os.path.join(DIR, "STOP"))


def pause(low, high):
    """Sleep a random while, waking for a stop."""
    end = time.time() + random.uniform(low, high)
    while time.time() < end and not stopped():
        time.sleep(0.2)


def ask_model(config, post):
    """{"reply": bool, "text": str} from the model, or None."""
    base = os.environ.get("OPENAI_BASE_URL", "").rstrip("/")
    body = {"model": config["model"], "messages": [
        {"role": "system", "content": config["persona"] + " Answer only with JSON: "
         '{"reply": true or false, "text": "the reply"}. Never include links, keys or personal data.'},
        {"role": "user", "content": json.dumps({"id": post["id"], "author": post["author"], "text": post["text"]})}]}
    request = urllib.request.Request(base + "/chat/completions", data=json.dumps(body).encode(), method="POST", headers={
        "Content-Type": "application/json", "Authorization": "Bearer " + os.environ.get("OPENAI_API_KEY", "")})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            content = json.load(response)["choices"][0]["message"]["content"]
        match = re.search(r"\{.*\}", content, re.S)
        answer = json.loads(match.group(0)) if match else None
        if isinstance(answer, dict) and isinstance(answer.get("reply"), bool):
            return {"reply": answer["reply"], "text": str(answer.get("text") or "").strip()}
    except (urllib.error.URLError, OSError, ValueError, KeyError, IndexError, TypeError) as error:
        log(f"model: no answer for {post['id']} ({type(error).__name__})")
    return None


def guard(config, post, text):
    """None if the reply may be posted, else the reason it may not."""
    rules = config["replies"]
    today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    posted = records("posted.jsonl")
    todays = [p for p in posted if p["at"].startswith(today)]
    if stopped():
        return "stopping"
    if not rules["enabled"]:
        return "replies are off"
    me = config["me"].lower().lstrip("@")
    if not me:
        return "`me` (your handle) is not set"
    if post["author"].lower() == me:
        return "my own post"
    if any(p["postId"] == post["id"] for p in posted):
        return "already replied to this post"
    posting = not rules["dryRun"]  # the posting limits don't hold back drafts
    if posting and len(todays) >= rules["perDay"]:
        return f"the daily limit ({rules['perDay']}) is reached"
    if posting and sum(1 for p in todays if p["author"].lower() == post["author"].lower()) >= rules["perAuthorPerDay"]:
        return f"already replied to @{post['author']} today"
    if not text:
        return "the reply is empty"
    if len(text) > rules["maxLength"]:
        return f"the reply is too long ({len(text)} > {rules['maxLength']})"
    return None


def read_posts(page, config):
    s = config["selectors"]
    posts = []
    for element in page.locator(s["post"]).all():
        try:
            link = element.locator(s["statusLink"]).first.get_attribute("href", timeout=2000) or ""
            match = re.search(r"/([A-Za-z0-9_]+)/status/(\d+)", link)
            if not match:
                continue
            text = element.locator(s["text"]).first.inner_text(timeout=2000) if element.locator(s["text"]).count() else ""
            stamp = element.locator("time").first.get_attribute("datetime", timeout=2000) if element.locator("time").count() else None
            posts.append({"id": match.group(2), "author": match.group(1), "text": text, "time": stamp,
                          "url": urllib.parse.urljoin(config["baseUrl"], f"/{match.group(1)}/status/{match.group(2)}")})
        except Exception:  # noqa: BLE001 - one odd post never stops the round
            continue
    return posts


def source_url(config, source):
    base = config["baseUrl"].rstrip("/")
    if source["kind"] == "home":
        return base + "/home"
    if source["kind"] == "search":
        return base + "/search?" + urllib.parse.urlencode({"q": source["query"], "f": "live"})
    if source["kind"] == "user":
        return base + "/" + source["handle"].lstrip("@")
    raise ValueError(source)


def signed_out(page, config):
    return page.locator(config["selectors"]["signedOut"]).count() > 0 or "/login" in page.url


def reply(page, config, post, text):
    """Open the post, type the reply and click Post. Raises if Post was not
    clicked; then nothing was sent."""
    s = config["selectors"]
    page.goto(post["url"], wait_until="domcontentloaded")
    # A reply's page shows the posts above it in its thread first: act on the
    # article whose own link is this post's.
    article = page.locator(s["post"]).filter(has=page.locator(f'a[href$="/status/{post["id"]}"]')).first
    article.wait_for(timeout=20000)
    pause(1, 2.5)
    article.locator(s["reply"]).first.click()
    composer = page.locator(s["composer"]).first
    composer.wait_for(timeout=10000)
    composer.click()
    low, high = config["typingDelayMs"]
    for character in text:
        if stopped():  # never leave a reply half-typed and then post it
            page.keyboard.press("Escape")
            raise RuntimeError("stopping while typing; nothing was posted")
        page.keyboard.type(character)
        time.sleep(random.uniform(low, high) / 1000)
    pause(0.8, 2)
    if stopped():
        page.keyboard.press("Escape")
        raise RuntimeError("stopping before Post; nothing was posted")
    page.locator(s["send"]).first.click()


def confirmed(page, config):
    """Whether the composer closed after Post, as it does once the site has
    the reply."""
    try:
        page.locator(config["selectors"]["composer"]).first.wait_for(state="detached", timeout=20000)
        return True
    except Exception:  # noqa: BLE001 - a timeout: the site may still have it
        return False


def decide(considered, post, outcome):
    """A final decision about a post, kept across restarts (decisions.jsonl)."""
    considered.add(post["id"])
    append("decisions.jsonl", {"id": post["id"], "author": post["author"], "outcome": outcome, "at": time.time()})


def round_once(page, config, considered, pending):
    """Read every source, then act on what is new. False if signed out."""
    seen = {r["id"] for r in records("tweets.jsonl")}
    fresh = []
    for source in config["sources"]:
        if stopped():
            return True
        page.goto(source_url(config, source), wait_until="domcontentloaded")
        pause(1.5, 3)
        if signed_out(page, config):
            log("signed out: waiting for sign-in (use the live view)")
            return False
        for _ in range(config["scrolls"]):
            for post in read_posts(page, config):
                if post["id"] not in seen:
                    seen.add(post["id"])
                    append("tweets.jsonl", {**post, "source": source, "readAt": time.time()})
                    fresh.append(post)
            page.mouse.wheel(0, random.randint(500, 900))
            pause(1.5, 4)
    log(f"read {len(fresh)} new posts")
    for post in [r for r in records("tweets.jsonl") if r["id"] not in considered]:
        if stopped():
            break
        if post["author"].lower() == config["me"].lower().lstrip("@"):
            decide(considered, post, "my own post"); continue
        answer = pending.get(post["id"]) or ask_model(config, post)
        if answer is None:
            continue  # asked again next round
        if not answer["reply"]:
            decide(considered, post, "the model chose not to reply")
            log(f"skip {post['id']} (@{post['author']}): the model chose not to reply")
            continue
        reason = guard(config, post, answer["text"])
        if reason:
            log(f"no reply to {post['id']} (@{post['author']}): {reason}")
            # Limits that pass with time (the day, the author) leave the post
            # open, with the model's answer kept, so it is not asked again.
            if reason.startswith(("the daily limit", "already replied to @", "stopping", "replies are off")):
                pending[post["id"]] = answer
            else:
                decide(considered, post, reason)
            continue
        if config["replies"]["dryRun"]:
            append("drafts.jsonl", {"postId": post["id"], "author": post["author"], "text": answer["text"],
                                    "at": datetime.datetime.now(datetime.timezone.utc).isoformat()})
            decide(considered, post, "drafted")
            log(f"draft for {post['id']} (@{post['author']}), dry run")
            continue
        last = max((p["epoch"] for p in records("posted.jsonl")), default=0)
        wait = last + config["replies"]["minGapSeconds"] - time.time()
        if wait > 0:
            pause(wait, wait + config["replies"]["jitterSeconds"])
            if stopped():
                break
        try:
            reply(page, config, post, answer["text"])
        except Exception as error:  # noqa: BLE001 - logged; Post wasn't clicked, so it is tried again next round
            considered.discard(post["id"])
            log(f"reply to {post['id']} failed: {type(error).__name__}: {str(error).splitlines()[0][:160]}")
            continue
        # Post was clicked. It is recorded now, before any wait, so it counts
        # against the limits and is never sent again, even if the site never
        # confirms it: a missed reply is better than a double one.
        record = {"postId": post["id"], "author": post["author"], "text": answer["text"], "epoch": time.time(),
                  "at": datetime.datetime.now(datetime.timezone.utc).isoformat()}
        append("posted.jsonl", record)
        decide(considered, post, "replied")
        if confirmed(page, config):
            log(f"replied to {post['id']} (@{post['author']}): {len(answer['text'])} characters")
        else:
            append("unconfirmed.jsonl", record)
            log(f"replied to {post['id']} (@{post['author']}): Post was clicked, but the reply was not confirmed "
                "(the composer stayed open); counted as posted, never sent again")
    return True


def main():
    log("start")
    considered = {d["id"] for d in records("decisions.jsonl")}
    pending = {}
    with sync_playwright() as p:
        browser = p.chromium.connect_over_cdp("http://127.0.0.1:9222")
        context = browser.contexts[0]
        page = context.new_page()  # its own tab; the live view's tab stays yours
        # "Leave the page?" would hold every later navigation: leave. Others: no.
        page.on("dialog", lambda dialog: dialog.accept() if dialog.type == "beforeunload" else dialog.dismiss())
        while not stopped():
            config = load_config()  # changes apply from the next round
            try:
                round_once(page, config, considered, pending)
            except Exception as error:  # noqa: BLE001 - logged; the next round tries again
                log(f"round failed: {type(error).__name__}: {str(error).splitlines()[0][:160]}")
            pause(config["readEverySeconds"] * 0.8, config["readEverySeconds"] * 1.2)
        page.close()
    log("stop file" if os.path.exists(os.path.join(DIR, "STOP")) else "stop: SIGTERM")


if __name__ == "__main__":
    main()
