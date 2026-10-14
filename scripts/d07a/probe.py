#!/usr/bin/env python3
"""D07a guest probe, run inside the browser VM. Test-only.

  python3 probe.py PHASE SITE

Attaches to the VM's running Chromium over DevTools (127.0.0.1:9222), as an
agent would, and prints one JSON object. SITE is the stand-in on the Mac
(http://host-1.koala.internal:PORT). Each step records an error, with the
page's address, title and first text, instead of stopping the probe.
  PHASE 1: read the stand-in's page, sign in through its form (a cookie that
           lasts a day), check /whoami, open a public site, take a page
           screenshot, and leave the stand-in's banner on screen.
  PHASE 2, 3: after stop and start (2), or after the VM was removed and
           created again with the same volume (3): is the session still there?"""
import json
import sys
import time

from playwright.sync_api import sync_playwright

PHASE, SITE = sys.argv[1], sys.argv[2]
out = {"phase": PHASE, "errors": {}}


def step(name, page, fn):
    try:
        out[name] = fn()
    except Exception as error:  # noqa: BLE001 - recorded with the page's state
        try:
            where = {"url": page.url, "title": page.title(), "text": page.locator("body").inner_text(timeout=3000)[:300]}
        except Exception:  # noqa: BLE001
            where = {"url": page.url}
        out["errors"][name] = {"error": f"{type(error).__name__}: {str(error).splitlines()[0][:200]}", **where}


with sync_playwright() as p:
    started = time.time()
    browser = p.chromium.connect_over_cdp("http://127.0.0.1:9222")
    out["attachSeconds"] = round(time.time() - started, 2)
    out["version"] = browser.version
    context = browser.contexts[0]
    page = context.pages[0] if context.pages else context.new_page()
    out["userAgent"] = page.evaluate("navigator.userAgent")
    if PHASE == "1":
        step("title", page, lambda: (page.goto(SITE + "/", wait_until="load"), page.locator("#title").inner_text())[1])

        def sign_in():
            page.goto(SITE + "/login", wait_until="load")
            page.fill("input[name=user]", "koala")
            with page.expect_navigation():
                page.click("button[type=submit]")
            return {"url": page.url, "who": page.locator("#who").inner_text()}
        step("signIn", page, sign_in)

        def public():
            started = time.time()
            page.goto("https://example.com/", wait_until="load", timeout=60000)
            return {"title": page.title(), "documentation": "documentation" in page.locator("body").inner_text(),
                    "seconds": round(time.time() - started, 2)}
        step("public", page, public)
        step("pageScreenshot", page, lambda: (page.screenshot(path="/tmp/d07a-page.png"), "/tmp/d07a-page.png")[1])
        step("banner", page, lambda: (page.goto(SITE + "/banner", wait_until="load"), page.wait_for_timeout(1500), page.url)[2])
    else:
        step("whoami", page, lambda: (page.goto(SITE + "/whoami", wait_until="load"), page.locator("#who").inner_text())[1])
    out["cookies"] = sorted(c["name"] for c in context.cookies() if c["name"].startswith("d07"))
    # Leaving without browser.close(): the driver disconnects, and the VM's
    # Chromium, with its pages, keeps running for the live view.
print(json.dumps(out, indent=1))
