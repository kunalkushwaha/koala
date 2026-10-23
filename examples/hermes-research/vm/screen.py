"""The research agent's screen, for a person signing in to a site.

Run as the user `hermes`, with Hermes's Python (the template's notes give the
command):

  koala exec --user hermes VM -- /opt/hermes/.venv/bin/python /opt/research/vm/screen.py COMMAND

  signin    start the screen, take control from the agent, open the browser
  done      close the browser cleanly, give control back to the agent
  status    who has control, and what is running
  shutdown  (start.sh, on `koala stop`) close the browser, release control,
            stop the screen

You watch and use the screen in your own browser, through the live view on
your Mac (start.sh runs it). The browser is the agent's own Chromium, on the
profile start.sh chose for the sign-in mode, so what you sign in to is what
the agent uses afterwards. While you have control, Hermes refuses the agent's
browser tools (its control "lease").
"""
import json
import os
import pathlib
import socket
import subprocess
import sys
import time
import urllib.request

sys.path.insert(0, "/opt/hermes")
os.environ.setdefault("HERMES_HOME", "/opt/data")
# The gateway's browser (start.sh records it): koala exec doesn't get the
# VM's process environment, and the person's browser must be the agent's.
try:
    _executable = open("/opt/data/.research/browser-executable").read().strip()
except OSError:
    _executable = ""
if _executable:
    os.environ["AGENT_BROWSER_EXECUTABLE_PATH"] = _executable

from tools.bot_desktop import browser, lease, runtime  # noqa: E402

STATE = pathlib.Path("/opt/data/.research")
VIEWER = "koala-live-view"
VIEW_DEVTOOLS = "--remote-debugging-port=9223"  # loopback only: Chromium's default address


def say(text):
    print(text, flush=True)


def profile():
    """The profile start.sh chose for this boot (sign-in on: the browser volume)."""
    try:
        return (STATE / "browser-profile").read_text().strip()
    except OSError:
        sys.exit("The VM hasn't finished starting (no browser profile chosen yet). Try again in a moment.")


def hermes(*argv, check=True):
    env = dict(os.environ, AGENT_BROWSER_PROFILE=profile())
    p = subprocess.run(["hermes", *argv], env=env, capture_output=True, text=True)
    if check and p.returncode:
        sys.exit(f"hermes {' '.join(argv)} failed: {(p.stdout + p.stderr).strip()[-400:]}")
    return p


def browser_pid(path):
    """The pid of the Chromium running on `path`, from its SingletonLock (HOST-PID), if the lock
    is this boot's (the VM's hostname changes at every boot) and the pid is alive."""
    try:
        host, _, pid = os.readlink(os.path.join(path, "SingletonLock")).rpartition("-")
        if host != socket.gethostname():
            return None
        os.kill(int(pid), 0)
        return int(pid)
    except (OSError, ValueError):
        return None


def clear_stale_lock(path):
    """With no browser running on `path`, remove a lock a crash or an earlier boot left: Chromium
    would take it for another computer's and refuse the profile."""
    if browser_pid(path) is None:
        for name in ("SingletonLock", "SingletonCookie", "SingletonSocket"):
            try:
                os.unlink(os.path.join(path, name))
            except OSError:
                pass


def close_browser(path, wait=15):
    """Close the Chromium on `path` as automation tools do: Browser.close over DevTools, so it
    writes its cookies and session; only if that fails, SIGTERM. True when none is left."""
    pid = browser_pid(path)
    if pid is None:
        return True
    port = browser.running_instance_cdp_port(path)
    if port:
        try:
            from websockets.sync.client import connect
            info = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/version", timeout=5))
            with connect(info["webSocketDebuggerUrl"], open_timeout=5, max_size=None) as ws:
                ws.send(json.dumps({"id": 1, "method": "Browser.close"}))
                try:
                    ws.recv(timeout=5)
                except Exception:
                    pass  # the connection ends as the browser closes
        except Exception as error:
            say(f"browser: DevTools close failed ({type(error).__name__}); sending SIGTERM")
            os.kill(pid, 15)
    else:
        os.kill(pid, 15)
    for _ in range(wait * 10):
        if browser_pid(path) is None:
            return True
        time.sleep(0.1)
    return False


def signin():
    path = profile()
    if "browser-ephemeral" in path:
        say("Note: sign-in is off. What you sign in to now is forgotten when the VM restarts; "
            "see the guide's 'Signing in to sites' to keep it.")
    hermes("computer-use", "screen", "start")
    lease.acquire(VIEWER, reason="A person is signing in through Koala's live view")
    if browser_pid(path) is None:
        clear_stale_lock(path)
        exe = browser.executable()
        if not exe:
            sys.exit("No Chromium for the screen was found in the image.")
        env = dict(os.environ, **runtime.published_env())
        log = open(STATE / "view-browser.log", "ab")
        # Hermes's dock asks for any free DevTools port (=0), and Chromium then reports
        # navigator.webdriver = true. A fixed loopback port, as the X agent example
        # used, reports false; the agent still finds it (DevToolsActivePort).
        argv = [VIEW_DEVTOOLS if a == "--remote-debugging-port=0" else a for a in browser.dock_argv(exe, path)]
        subprocess.Popen(argv, env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
        for _ in range(100):
            if browser.running_instance_cdp_port(path):
                break
            time.sleep(0.1)
    say("You have control of the screen; the agent's browser tools wait until you are done.")
    say("Open the live view on your Mac (koala inspect shows its port): http://127.0.0.1:PORT/vnc.html")
    say("Sign in to the site in the browser there. Then run this command with `done` instead of `signin`.")


def done():
    closed = close_browser(profile())
    lease.release(VIEWER)
    say("The browser is closed and its sign-ins are saved." if closed
        else "The browser didn't close within 15 s; its newest changes may not be saved.")
    say("The agent has control again.")


def status():
    current = lease.get()
    say(f"control: {'a person (' + (current.viewer_id or '?') + ')' if current.holder == lease.HUMAN else 'the agent'}")
    say(f"screen: {'running' if (runtime.state_dir() / 'rfb.sock').exists() else 'stopped'}")
    say(f"browser: {'open' if browser_pid(profile()) else 'closed'} (profile {profile()})")


def shutdown():
    """On `koala stop`: the browser first (its cookies), then control, then the screen. A stop
    doesn't wait for a person: control is released whoever holds it."""
    path = profile()
    had_browser = browser_pid(path) is not None
    closed = close_browser(path, wait=8)
    holder = lease.get().holder
    lease.release()
    hermes("computer-use", "screen", "stop", "--force", check=False)
    say(("the browser closed cleanly" if closed else "the browser didn't close in time") if had_browser
        else "no browser was open")
    say(f"control was with {'a person' if holder == lease.HUMAN else 'the agent'}; it is with the agent now")


commands = {"signin": signin, "done": done, "status": status, "shutdown": shutdown}
if len(sys.argv) != 2 or sys.argv[1] not in commands:
    sys.exit("usage: screen.py signin|done|status")
commands[sys.argv[1]]()
