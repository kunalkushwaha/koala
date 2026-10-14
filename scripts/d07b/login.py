#!/usr/bin/env python3
"""D07b test helper: what you would do in the live view — sign in to the site
in your own tab — done over DevTools. Test-only.

  python3 login.py SITE USERNAME"""
import sys

from playwright.sync_api import sync_playwright

SITE, USERNAME = sys.argv[1:3]
with sync_playwright() as p:
    context = p.chromium.connect_over_cdp("http://127.0.0.1:9222").contexts[0]
    page = context.new_page()
    page.goto(SITE + "/login", wait_until="load")
    page.fill("input[name=username]", USERNAME)
    page.fill("input[name=password]", "not-a-real-password")
    with page.expect_navigation():
        page.click("button[type=submit]")
    print(page.url)
    page.close()
