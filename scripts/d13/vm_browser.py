"""D13: run in the VM as hermes, with Hermes's Python (copied in by run.py).

  vm_browser.py person-set VALUE   in the screen's browser (the person's), over DevTools:
                                   open example.com and set the cookie d13=VALUE
  vm_browser.py person-webdriver   the screen's browser: what navigator.webdriver tells sites
  vm_browser.py agent-get          with the agent's browser tools: open example.com and
                                   print the page's cookies, or the tool's refusal

The profile is the one start.sh chose for this boot.
"""
import json
import os
import sys
import time
import urllib.request

sys.path.insert(0, "/opt/hermes")
os.environ.setdefault("HERMES_HOME", "/opt/data")
PROFILE = open("/opt/data/.research/browser-profile").read().strip()
os.environ["AGENT_BROWSER_PROFILE"] = PROFILE


def person_set(value):
    from tools.bot_desktop import browser
    from websockets.sync.client import connect
    port = browser.running_instance_cdp_port(PROFILE)
    if not port:
        sys.exit("no screen browser on " + PROFILE)
    pages = [t for t in json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=5))
             if t.get("type") == "page"]
    with connect(pages[0]["webSocketDebuggerUrl"], open_timeout=5, max_size=None) as ws:
        def call(n, method, params):
            ws.send(json.dumps({"id": n, "method": method, "params": params}))
            while True:
                reply = json.loads(ws.recv(timeout=30))
                if reply.get("id") == n:
                    return reply
        call(1, "Page.navigate", {"url": "https://example.com/"})
        time.sleep(3)
        reply = call(2, "Runtime.evaluate", {"expression": f"document.cookie='d13={value}; max-age=86400; path=/'; "
                                                            "document.cookie", "returnByValue": True})
        print("PERSON " + str(reply.get("result", {}).get("result", {}).get("value")))


def person_webdriver():
    """What the screen's browser (the person's) tells sites: navigator.webdriver."""
    from tools.bot_desktop import browser
    from websockets.sync.client import connect
    port = browser.running_instance_cdp_port(PROFILE)
    if not port:
        sys.exit("no screen browser on " + PROFILE)
    page = [t for t in json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=5))
            if t.get("type") == "page"][0]
    with connect(page["webSocketDebuggerUrl"], open_timeout=5) as ws:
        ws.send(json.dumps({"id": 1, "method": "Runtime.evaluate",
                            "params": {"expression": "String(navigator.webdriver)", "returnByValue": True}}))
        print("PERSON webdriver=" + json.loads(ws.recv(timeout=10))["result"]["result"]["value"])


def agent_get():
    from tools.browser_tool import browser_console, browser_navigate
    nav = browser_navigate("https://example.com/", task_id="d13")
    if "human_has_control" in nav:
        print("AGENT refused: human_has_control")
        return
    print("AGENT COOKIE=" + str(browser_console(expression="document.cookie", task_id="d13")))


if sys.argv[1] == "person-set":
    person_set(sys.argv[2])
elif sys.argv[1] == "person-webdriver":
    person_webdriver()
else:
    agent_get()
