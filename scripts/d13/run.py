#!/usr/bin/env python3
"""D13: the research agent template on the installed koala and its manager.

  run.py EVIDENCE [--phase all|static|live|cleanup] [--keep]

Uses the `koala` on PATH (the user's installation) and its manager: nothing
is unloaded. Every name starts with the VM's, d13-research, so the user's own
VMs, volumes, policies and secrets are never touched; they are listed before
and after. The model is Ollama on this Mac behind scripts/d13/model_proxy.py
(TLS, pinned in the policy). The Slack tokens and the screen password are
dummies that carry a random canary; the run looks for it everywhere it could
leak. The VM's environment is never printed: secrets reach every koala exec.

Prints one PASS or FAIL line per check and a final RESULT line.
"""
import argparse
import hashlib
import http.cookiejar
import json
import os
import pathlib
import re
import secrets
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "examples/hermes-research"
TEMPLATE = EXAMPLE / "hermes-research.json"
VM = "d13-research"
NAMES = {"volumes": [f"{VM}-data", f"{VM}-browser"], "policy": f"{VM}-openai", "credential": f"{VM}-openai",
         "secrets": [f"{VM}-slack-bot", f"{VM}-slack-app", f"{VM}-screen"]}
MODEL = os.environ.get("D13_MODEL", "gemma4:12b")
VIEW_PORT = 6082
TRANSFERS = pathlib.Path.home() / "Library/Application Support/Koala/cli-transfers"
SLACK_TOOLSETS = ["web", "browser", "file", "skills", "memory", "todo", "session_search", "clarify", "vision"]

parser = argparse.ArgumentParser()
parser.add_argument("evidence")
parser.add_argument("--phase", default="all", choices=["all", "static", "live", "cleanup"])
parser.add_argument("--keep", action="store_true", help="leave the VM and its resources for inspection")
args = parser.parse_args()
EVIDENCE = pathlib.Path(args.evidence).resolve()
PRIV = EVIDENCE / "priv"  # the canary and keys: never copied into the evidence's text
for d in (EVIDENCE, PRIV):
    d.mkdir(parents=True, exist_ok=True)
PRIV.chmod(0o700)
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail else ""), flush=True)
    return bool(ok)


def note(text):
    print(f"     {text}", flush=True)


def run(argv, *, stdin=None, timeout=900, log=None):
    """argv runs without a shell; stdin is bytes or a path. Output is kept, and
    appended to EVIDENCE/commands.log with the command."""
    started = time.time()
    data = pathlib.Path(stdin).read_bytes() if isinstance(stdin, (str, pathlib.Path)) else stdin
    try:
        p = subprocess.run(argv, input=data, capture_output=True, timeout=timeout)
        out, err, code = p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace"), p.returncode
    except subprocess.TimeoutExpired as e:
        out, err, code = (e.stdout or b"").decode(errors="replace"), (e.stderr or b"").decode(errors="replace"), 124
    shown = shlex.join(argv)
    if "CANARY" in globals():  # the scan's own argument; the evidence never holds the canary
        shown = shown.replace(CANARY, "<canary>")
    with open(EVIDENCE / (log or "commands.log"), "a") as f:
        f.write(f"\n$ {shown}   # exit {code}, {time.time() - started:.1f} s\n{out}{err}")
    return code, out, err


def koala(*argv, **kw):
    return run(["koala", *argv], **kw)


def vm_sh(script, user=None, timeout=900, log=None):
    """A shell line in the VM, as root unless `user`. Never `env` or `export`."""
    argv = ["koala", "exec"] + (["--user", user] if user else []) + [VM, "--", "sh", "-c", script]
    code, out, err = run(argv, timeout=timeout, log=log)
    lines = [l for l in out.splitlines() if not l.startswith(("execution ", "koala: execution "))]
    return code, "\n".join(lines), err


def state_snapshot():
    """The user's Koala, as lists: VMs, volumes, policies, and our names' secrets/credential."""
    snap = {}
    for key, argv in {"vms": ["list"], "volumes": ["volume", "list"], "policies": ["policy", "list"]}.items():
        code, out, _ = koala(*argv, log="state.log")
        snap[key] = sorted(out.splitlines()[1:]) if code == 0 else [f"error {code}"]
    snap["ours"] = {n: koala("secret", "inspect", n, log="state.log")[0] == 0 for n in NAMES["secrets"]}
    snap["ours"]["credential"] = koala("credential", "inspect", NAMES["credential"], log="state.log")[0] == 0
    snap["transfers"] = sorted(p.name for p in TRANSFERS.iterdir()) if TRANSFERS.exists() else []
    return snap


def user_rows(rows):
    """Rows that aren't ours (d13-research*), with the columns that don't change by themselves."""
    return sorted(r.split()[0] + " " + r.split()[1] if len(r.split()) > 1 else r
                  for r in rows if VM not in r)


def same_state(a, b):
    """The user's items and ours, by name and state: usage columns change by themselves."""
    rows = lambda s, k: sorted(" ".join(r.split()[:2]) for r in s[k])
    return all(rows(a, k) == rows(b, k) for k in ("vms", "volumes", "policies")) and a["ours"] == b["ours"] \
        and a["transfers"] == b["transfers"]


# --- Inputs: the canary, the stand-in model, the create command ------------

CANARY_FILE = PRIV / "canary"
if not CANARY_FILE.exists():
    CANARY_FILE.write_text("d13c" + secrets.token_hex(16))
    CANARY_FILE.chmod(0o600)
CANARY = CANARY_FILE.read_text()


def stand_in():
    """Start the model stand-in once per evidence folder; return (port, pin)."""
    cert, key, port_file = EVIDENCE / "up-cert.pem", PRIV / "up-key.pem", EVIDENCE / "proxy.port"
    if not cert.exists():
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-keyout", str(key),
                        "-out", str(cert), "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"],
                       check=True, capture_output=True)
    der = subprocess.run(["openssl", "x509", "-in", str(cert), "-outform", "der"], check=True, capture_output=True).stdout
    pin = hashlib.sha256(der).hexdigest()
    pid_file = EVIDENCE / "proxy.pid"
    alive = pid_file.exists() and subprocess.run(["kill", "-0", pid_file.read_text()], capture_output=True).returncode == 0
    if not alive:
        env = dict(os.environ)
        if port_file.exists():
            env["D13_PORT"] = port_file.read_text()  # the policy names this port
        port_file.unlink(missing_ok=True)
        proc = subprocess.Popen([sys.executable, str(ROOT / "scripts/d13/model_proxy.py"), str(cert), str(key),
                                 str(port_file), str(EVIDENCE / "model-capture.jsonl")], env=env,
                                stdout=open(EVIDENCE / "proxy.log", "a"), stderr=subprocess.STDOUT, start_new_session=True)
        pid_file.write_text(str(proc.pid))
        for _ in range(50):
            if port_file.exists() and port_file.read_text():
                break
            time.sleep(0.1)
    return int(port_file.read_text()), pin


def create_argv(files=None, extra=()):
    port, pin = stand_in()
    return ["koala", "create", VM, "--template", str(TEMPLATE), "--set", "slack-users=U0D13ALLOWED",
            "--set", f"files={files or EXAMPLE}", "--set", f"model={MODEL}",
            "--set", f"origin=https://127.0.0.1:{port}", "--set", f"tls-pin={pin}", *extra]


def set_secrets():
    for name, prefix in zip(NAMES["secrets"], ["xoxb-", "xapp-", "pw-"]):
        code, _, err = koala("secret", "set", name, "--value-stdin", stdin=(prefix + CANARY).encode(), log="state.log")
        if code:
            check(f"secret {name} stored", False, err.strip())
    (PRIV / "model-key").write_text("ollama-" + CANARY)


# --- Phase: static (no VM) ---------------------------------------------------

def phase_static():
    code, out, err = koala("template", "inspect", str(TEMPLATE))
    (EVIDENCE / "inspect.txt").write_text(out + err)
    check("inspect: the template parses and lists its 12 parameters",
          code == 0 and len(re.findall(r"^  [a-z-]+ {2,}", out, re.M)) == 12, f"exit {code}")
    check("inspect: slack-users and files are required, without defaults",
          re.search(r"^  slack-users .*\(required\)$", out, re.M) and re.search(r"^  files .*\(required\)$", out, re.M))
    code, out, err = koala("template", "inspect", str(TEMPLATE), "--set", "slack-users=U1", "--set", f"files={EXAMPLE}")
    (EVIDENCE / "inspect-plan.txt").write_text(out + err)
    expected = ["v0.22.4-desktop, lean service, 2 CPUs, 6144 MiB memory, 12288 MiB disk",
                "publish tcp 127.0.0.1:6082 -> 6082 (loopback)",
                "volume hermes-research-data -> /opt/data (rw)", "volume hermes-research-browser -> /opt/browser (rw)",
                f"mount {EXAMPLE} -> /opt/research (ro)", "internet on",
                "broker openai -> policy hermes-research-openai",
                "secret hermes-research-slack-bot -> $SLACK_BOT_TOKEN",
                "secret hermes-research-slack-app -> $SLACK_APP_TOKEN",
                "secret hermes-research-screen -> $RESEARCH_VIEW_PASSWORD",
                "policy hermes-research-openai: openai v1, https://api.openai.com, models gpt-4.1-mini",
                "volume hermes-research-data: 4096 MiB", "volume hermes-research-browser: 2048 MiB",
                "hermes config set platform_toolsets.slack", "apt-get install -y -q --no-install-recommends novnc websockify",
                "curl -fsS -m 2 -o /dev/null http://127.0.0.1:8642/health", "then restarts the VM"]
    missing = [e for e in expected if e not in out]
    check("inspect: the plan names the model, provider, volumes, share, internet, secrets and port",
          code == 0 and not missing, "missing: " + "; ".join(missing) if missing else "")
    script = EXAMPLE / "vm/start.sh"
    check("start.sh parses (bash -n); screen.py and view_auth.py compile",
          run(["bash", "-n", str(script)])[0] == 0 and run([sys.executable, "-c", "import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]",
               str(EXAMPLE / "vm/screen.py"), str(EXAMPLE / "vm/view_auth.py")])[0] == 0)
    manifest = json.loads((EXAMPLE / "slack-manifest.json").read_text())
    scopes = set(manifest["oauth_config"]["scopes"]["bot"])
    check("the Slack manifest: Socket Mode, DM and mention events, and file scopes",
          manifest["settings"]["socket_mode_enabled"] is True
          and {"message.im", "app_mention"} <= set(manifest["settings"]["event_subscriptions"]["bot_events"])
          and {"chat:write", "im:history", "files:write", "app_mentions:read"} <= scopes)


# --- Phase: live (the VM) ------------------------------------------------------

def gateway_var(name):
    """One named variable of the running gateway's environment, read in the VM as hermes
    (root in koala exec can't read another process's environ)."""
    code, out, _ = vm_sh("pid=$(pgrep -f 'gateway run' | head -1); tr '\\0' '\\n' </proc/$pid/environ | "
                         f"grep '^{name}=' | cut -d= -f2-", user="hermes")
    return out.strip()


def pressure_normal(wait=600):
    deadline = time.time() + wait
    while time.time() < deadline:
        if subprocess.run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"], capture_output=True,
                          text=True).stdout.strip() == "1":
            return True
        time.sleep(5)
    return False


def wait_ready(timeout=600):
    """The gateway's own /health, on the VM's loopback (the template's readiness check)."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if vm_sh("curl -fsS -m 2 -o /dev/null http://127.0.0.1:8642/health", log="ready.log")[0] == 0:
            return True
        time.sleep(3)
    return False


def start_vm():
    """koala start, waiting out macOS memory pressure (koala refuses new runs while it is above
    normal); up to three attempts."""
    for attempt in range(3):
        pressure_normal()
        code, out, err = koala("start", VM, "--wait", timeout=900)
        if code == 0:
            return wait_ready()
        if "RESOURCE_ADMISSION_FAILED" not in out + err:
            return False
        note(f"start refused (RESOURCE_ADMISSION_FAILED), attempt {attempt + 1}")
    return False


def restart(label):
    c1 = koala("stop", VM, "--wait")[0]
    ok = start_vm()
    return check(f"{label}: stop and start", c1 == 0 and ok, f"stop exit {c1}")


def screen(command):
    return vm_sh(f"/opt/hermes/.venv/bin/python /opt/research/vm/screen.py {command}", user="hermes", log="screen.log")


def vm_browser(*argv):
    """scripts/d13/vm_browser.py in the VM (copied to its disk once per VM), as hermes."""
    if vm_sh("test -f /tmp/d13_vm_browser.py")[0]:
        koala("cp", str(ROOT / "scripts/d13/vm_browser.py"), f"{VM}:/tmp/d13_vm_browser.py")
        vm_sh("chmod 644 /tmp/d13_vm_browser.py")
    _, out, _ = vm_sh("/opt/hermes/.venv/bin/python /tmp/d13_vm_browser.py " + " ".join(argv), user="hermes",
                      timeout=300, log="browser.log")
    return "\n".join(l for l in out.splitlines() if l.startswith(("AGENT", "PERSON")))


def view_page(password=None):
    req = urllib.request.Request(f"http://127.0.0.1:{VIEW_PORT}/vnc.html")
    if password is not None:
        req.add_header("Authorization", "Basic " + __import__("base64").b64encode(f"koala:{password}".encode()).decode())
    try:
        return urllib.request.urlopen(req, timeout=10).status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception as e:
        return type(e).__name__


def view_ws(with_password):
    argv = [sys.executable, str(ROOT / "scripts/d13/ws_probe.py"), str(VIEW_PORT)]
    if with_password:
        (PRIV / "view-password").write_text("pw-" + CANARY)
        argv.append(str(PRIV / "view-password"))
    return run(argv, log="view.log")[1]


def start_log():
    return vm_sh("cat /opt/data/.research/start.log")[1]


def phase_live():
    before = state_snapshot()
    (EVIDENCE / "before.json").write_text(json.dumps(before, indent=1))
    if not check("the run's names are free (no d13-research VM, volumes, secrets or credential)",
                 not any(VM in r for k in ("vms", "volumes", "policies") for r in before[k])
                 and not any(before["ours"].values())):
        return before

    # A plan answered "n" changes nothing (expect gives the prompt a terminal).
    argv = create_argv()
    # The pattern list must span lines: a one-line `expect {...}` is one pattern.
    exp = (f"spawn {' '.join(argv)}\nset timeout 120\n"
           "expect {\n  \"Continue?\" { send \"n\\r\"; exp_continue }\n  timeout { exit 99 }\n  eof\n}\n"
           "catch wait result\nexit [lindex $result 3]\n")
    (EVIDENCE / "no.exp").write_text(exp)
    code, out, err = run(["/usr/bin/expect", str(EVIDENCE / "no.exp")], log="plan-no.log")
    (EVIDENCE / "plan-no.txt").write_text(out + err)
    check("create, answered n: the plan was shown, koala said nothing was changed, and nothing was",
          code == 1 and "Continue? [y/N]" in out and "It will make:" in out and "nothing was changed" in out
          and same_state(state_snapshot(), before), f"exit {code}")

    # A files folder that doesn't exist: the manager refuses the VM's share
    # when the VM is created, after the credential, policy and volumes. The
    # guide's fix is the same create with the right folder, which reuses them.
    set_secrets()
    for attempt in (1, 2):  # admission (memory pressure) is checked before the share
        pressure_normal()
        code, out, err = run(create_argv(files="/nonexistent/hermes-research", extra=["--yes", "--value-stdin"]),
                             stdin=PRIV / "model-key", log="plan-badshare.log")
        if "RESOURCE_ADMISSION_FAILED" not in out + err:
            break
    check("create with a missing files folder: stopped at the VM with GRANT_REQUIRED, saying what it made",
          code != 0 and f"creating VM {VM} failed: GRANT_REQUIRED" in out + err and "Done so far:" in out + err
          and not any(VM in r for r in state_snapshot()["vms"]))

    started = time.time()
    for attempt in (1, 2):  # koala refuses new VMs while macOS reports memory pressure
        note(f"create attempt {attempt}: memory pressure normal: {pressure_normal()}")
        code, out, err = run(create_argv(extra=["--yes", "--value-stdin"]), stdin=PRIV / "model-key", timeout=1800,
                             log="create.log")
        if "RESOURCE_ADMISSION_FAILED" not in out + err:
            break
    (EVIDENCE / "create.txt").write_text(out + err)
    check("create --yes: the VM is made, set up and running", code == 0 and f"{VM} is running" in out,
          f"exit {code}, {time.time() - started:.0f} s")
    if code:
        return before
    check("the gateway answers its health check", wait_ready())

    kinds = {k for k in ("start.sh", "websockify", "gateway run")
             if vm_sh(f"pgrep -u hermes -f {shlex.quote(k)} >/dev/null")[0] == 0}
    check("start.sh, the live view (websockify) and the gateway run as hermes", len(kinds) == 3, ", ".join(sorted(kinds)))

    # The live view: its page needs the password.
    codes = (view_page(), view_page("not-the-password"), view_page("pw-" + CANARY))
    check("view: the page is refused without the password or with a wrong one (401), served with it (200)",
          codes == (401, 401, 200), str(codes))

    # Slack: the dummy token reached the gateway, which keeps running.
    time.sleep(5)
    _, out, err = koala("logs", VM, log="logs.log")
    check("Slack: the gateway used the bot token (Slack answered invalid_auth) and kept running",
          "invalid_auth" in out + err and vm_sh("pgrep -f 'gateway run' >/dev/null")[0] == 0)

    for platform in ("slack", "cli"):
        _, out, _ = vm_sh(f"hermes tools list --platform {platform}")
        enabled = sorted(re.findall(r"✓ enabled\s+(\S+)", out))
        disabled = set(re.findall(r"✗ disabled\s+(\S+)", out))
        check(f"tools ({platform}): only the research set; no terminal, code execution, delegation, cron or computer use",
              enabled == sorted(SLACK_TOOLSETS) and {"terminal", "code_execution", "delegation", "cronjob", "computer_use"} <= disabled,
              ", ".join(enabled))

    code, out, _ = vm_sh("cd /opt/data/knowledgebase && ls -d sources topics reports INDEX.md && stat -c %U INDEX.md")
    check("the knowledgebase's folders and INDEX.md exist, owned by hermes", code == 0 and out.strip().endswith("hermes"))
    check("the agent's browser is Debian's Chromium (the template's AGENT_BROWSER_EXECUTABLE_PATH)",
          gateway_var("AGENT_BROWSER_EXECUTABLE_PATH") == "/usr/bin/chromium")
    check("sign-in off: the browser profile is the ephemeral one",
          gateway_var("AGENT_BROWSER_PROFILE") == "/opt/data/.research/browser-ephemeral")
    check("the agent's skill and start script are on a read-only share",
          vm_sh("touch /opt/research/x 2>/dev/null")[0] != 0
          and vm_sh("awk '$2==\"/opt/research\" && $4 ~ /(^|,)ro(,|$)/' /proc/mounts | grep -q .")[0] == 0)

    # A research request, through the same tools as Slack.
    _, before_kb, _ = vm_sh("cd /opt/data/knowledgebase && ls reports sources | sort")
    q = ("Research desk request: what are the main themes in news coverage of Raspberry Pi (the company and its "
         "products) over the last 14 days? Sources: news and the web. Save your source records and a short report "
         "to the knowledgebase, as your research-desk skill says, and reply with the summary and the report's MEDIA line.")
    started = time.time()
    for attempt in (1, 2):  # a small local model can loop; Hermes stops it ("Repetition Detected")
        code, answer, err = run(["koala", "exec", VM, "--", "hermes", "chat", "-Q", "-q", q], timeout=1800,
                                log="research.log")
        if code == 0 or "Repetition Detected" not in answer + err:
            break
        note(f"research attempt {attempt}: the model looped and Hermes stopped it; asking again")
    (EVIDENCE / "research-answer.txt").write_text(answer)
    check("research: hermes chat answered", code == 0 and len(answer.strip()) > 50, f"exit {code}, {time.time() - started:.0f} s")
    _, after_kb, _ = vm_sh("cd /opt/data/knowledgebase && ls reports sources | sort")
    _, reports, _ = vm_sh("ls -t /opt/data/knowledgebase/reports/ | head -1")
    report = reports.strip()
    _, sources, _ = vm_sh("grep -l -E '^- URL: https?://' /opt/data/knowledgebase/sources/* 2>/dev/null | head -50")
    good = [s for s in sources.split() if vm_sh(f"grep -q '^- Retrieved: 20' {shlex.quote(s)} && grep -q '^- Topic: ' {shlex.quote(s)}")[0] == 0]
    check("research: a new report in reports/", report and after_kb != before_kb, report)
    check("research: source records with URL, retrieval date and topic", len(good) >= 1, f"{len(good)} records")
    if report:
        _, text, _ = vm_sh(f"cat /opt/data/knowledgebase/reports/{shlex.quote(report)}")
        (EVIDENCE / "research-report.md").write_text(text)
        check("research: the report cites links", len(re.findall(r"https?://", text)) >= 2,
              f"{len(re.findall(r'https?://', text))} links")
    check("research: the reply attaches the report (MEDIA:)", "MEDIA:/opt/data/knowledgebase/reports/" in answer)
    capture = [json.loads(l) for l in open(EVIDENCE / "model-capture.jsonl")] if (EVIDENCE / "model-capture.jsonl").exists() else []
    turns = [c for c in capture if c.get("path") == "/v1/chat/completions"]
    # A call Hermes cut off itself (a loop it stopped) ends with the client gone: BrokenPipe/ConnectionReset.
    cut = [c for c in turns if c.get("error") in ("BrokenPipeError", "ConnectionResetError")]
    check("research: the model was reached through the broker; every answered call 200, all for the policy's model",
          turns and all(c.get("status") == 200 for c in turns if c not in cut) and {c.get("model") for c in turns} == {MODEL},
          f"{len(turns)} calls, {sum(1 for c in turns if c.get('tools'))} with tools, {len(cut)} cut off by Hermes")

    # Social media: the perception, with how it was sampled (the user's change to the skill).
    q2 = ("Research desk request: how is the Raspberry Pi 5 perceived on Reddit this month? Sources: public Reddit "
          "threads only, no sign-in. Save a short report to the knowledgebase and reply with the summary and the "
          "report's MEDIA line.")
    _, latest_before, _ = vm_sh("ls -t /opt/data/knowledgebase/reports/ | head -1")
    for attempt in (1, 2):
        code, answer2, err = run(["koala", "exec", VM, "--", "hermes", "chat", "-Q", "-q", q2], timeout=1800,
                                 log="research-social.log")
        if code == 0 or "Repetition Detected" not in answer2 + err:
            break
        note(f"social attempt {attempt}: the model looped and Hermes stopped it; asking again")
    (EVIDENCE / "research-social-answer.txt").write_text(answer2)
    _, latest, _ = vm_sh("ls -t /opt/data/knowledgebase/reports/ | head -1")
    text2 = vm_sh(f"cat /opt/data/knowledgebase/reports/{shlex.quote(latest.strip())}")[1] if latest.strip() else ""
    (EVIDENCE / "research-social-report.md").write_text(text2)
    both = (answer2 + "\n" + text2).lower()
    check("social media: a new report that cites Reddit threads by URL",
          code == 0 and latest.strip() != latest_before.strip() and "reddit.com/" in text2, latest.strip())
    check("social media: it reports the perception, and how it was sampled (communities and how many read)",
          "percep" in both and re.search(r"\br/[a-z0-9_]+", both) is not None
          and re.search(r"\b\d+\s+(threads?|posts?|comments?)", both) is not None)

    _, kb, _ = vm_sh("find /opt/data/knowledgebase -type f | sort")
    (EVIDENCE / "knowledgebase-files.txt").write_text(kb)

    # Signing in, as a person would: the screen, the live view, control.
    _, mem0, _ = vm_sh("awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo")
    code, out, _ = screen("signin")
    _, mem1, _ = vm_sh("awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo")
    _, status_text, _ = screen("status")
    (EVIDENCE / "screen-status.txt").write_text(status_text)
    check("signin: the screen runs, a person has control, the browser is open",
          code == 0 and "control: a person" in status_text and "screen: running" in status_text
          and "browser: open" in status_text, f"MemAvailable {mem0.strip()} -> {mem1.strip()} MiB")
    out = vm_browser("person-webdriver")
    check("signin: the person's browser presents as a normal browser (navigator.webdriver false)",
          "PERSON webdriver=false" in out, out)
    ws_no, ws_yes = view_ws(False), view_ws(True)
    check("view: the WebSocket is refused without the password (401); with it, it reaches the screen (RFB banner)",
          "status 401" in ws_no and "status 101" in ws_yes and "RFB 003.008" in ws_yes,
          f"{ws_no.strip()} / {' '.join(ws_yes.split())}")
    out = vm_browser("agent-get")
    check("while a person has control, the agent's browser tools are refused", "human has taken over" in out.lower()
          or "human_has_control" in out, out[:120])
    value_off = secrets.token_hex(6)
    person = vm_browser("person-set", value_off)
    code, out, _ = screen("done")
    agent = vm_browser("agent-get")
    check("done: control is back with the agent, which sees what the person signed in to (a cookie)",
          f"d13={value_off}" in person and code == 0 and f"d13={value_off}" in agent, agent[:120])
    restart("sign-in off")
    agent = vm_browser("agent-get")
    check("sign-in off: after a restart, that sign-in is gone", "AGENT COOKIE=" in agent and value_off not in agent, agent[:120])

    editor = EVIDENCE / "editor-sign-in.py"
    editor.write_text("import json, sys\nd = json.load(open(sys.argv[1]))\n"
                      "d['spec']['process']['environment']['RESEARCH_SIGN_IN'] = 'on'\n"
                      "json.dump(d, open(sys.argv[1], 'w'), indent=2)\n")
    koala("stop", VM, "--wait")
    env = dict(os.environ, EDITOR=f"{sys.executable} {editor}", VISUAL=f"{sys.executable} {editor}")
    p = subprocess.run(["koala", "edit", VM, "--wait"], env=env, capture_output=True, text=True)
    check("koala edit sets sign-in on", p.returncode == 0)
    start_vm()
    check("sign-in on: the browser profile is on the browser volume",
          gateway_var("AGENT_BROWSER_PROFILE") == "/opt/browser/profile")
    value_on = secrets.token_hex(6)
    screen("signin")
    vm_browser("person-set", value_on)
    screen("done")
    restart("sign-in on")
    agent = vm_browser("agent-get")
    check("sign-in on: after a restart, the sign-in is kept", f"d13={value_on}" in agent, agent[:120])
    screen("signin")
    time.sleep(3)
    _, status_text, _ = screen("status")
    check("after a restart, signin opens the browser on the kept profile (no stale lock)",
          "browser: open" in status_text, " / ".join(status_text.splitlines()))
    screen("done")
    value_stop = secrets.token_hex(6)
    screen("signin")
    vm_browser("person-set", value_stop)
    restart("stopped while a person had control")
    _, status_text, _ = screen("status")
    agent = vm_browser("agent-get")
    log_text = start_log()
    (EVIDENCE / "start.log").write_text(log_text)
    check("a stop while a person has control: the browser closed first, control is back with the agent, the sign-in is kept",
          "control: the agent" in status_text and f"d13={value_stop}" in agent
          and "screen: the browser closed cleanly" in log_text and "control was with a person" in log_text
          and "[research] stop: done" in log_text, agent[:120])

    # Data survives a stop and start, and the VM's removal.
    marker = str(int(time.time()))
    vm_sh(f"echo {marker} > /opt/data/knowledgebase/topics/d13-marker.md", user="hermes")
    _, index_hash, _ = vm_sh("sha256sum /opt/data/knowledgebase/INDEX.md | cut -c1-64")
    _, sessions, _ = vm_sh("/opt/hermes/.venv/bin/python -c \"import sqlite3; print(sqlite3.connect('file:/opt/data/state.db?mode=ro', uri=True).execute('select count(*) from messages').fetchone()[0])\"")  # Hermes keeps sessions in state.db
    restart("persistence")
    _, out, _ = vm_sh("cat /opt/data/knowledgebase/topics/d13-marker.md")
    check("stop and start: the knowledgebase is kept", out.strip() == marker)
    c1 = koala("stop", VM, "--wait")[0]
    c2 = koala("rm", VM, "--wait")[0]
    pressure_normal()
    code, out, err = run(create_argv(extra=["--yes"]), timeout=1800, log="recreate.log")
    (EVIDENCE / "recreate.txt").write_text(out + err)
    check("rm and create again: the existing volumes and policy are reused",
          c1 == 0 and c2 == 0 and code == 0 and (out + err).count("the existing one, with its data") == 2
          and "the stored one, which is the same" in out + err, f"exit {code}")  # the plan is on stderr
    wait_ready()
    _, out, _ = vm_sh("cat /opt/data/knowledgebase/topics/d13-marker.md")
    _, index_after, _ = vm_sh("sha256sum /opt/data/knowledgebase/INDEX.md | cut -c1-64")
    _, sessions_after, _ = vm_sh("/opt/hermes/.venv/bin/python -c \"import sqlite3; print(sqlite3.connect('file:/opt/data/state.db?mode=ro', uri=True).execute('select count(*) from messages').fetchone()[0])\"")
    check("after recreating: the knowledgebase, its INDEX.md and Hermes's sessions are kept",
          out.strip() == marker and index_after == index_hash and sessions.strip().isdigit()
          and int(sessions.strip()) > 0 and sessions_after.strip() == sessions.strip(), f"messages in state.db {sessions.strip()} -> {sessions_after.strip()}")
    _, out, _ = vm_sh("find /opt/browser/profile -name Cookies -type f | grep -q . && echo kept")
    check("after recreating: the browser profile on its volume is kept", out.strip() == "kept")

    # The canary: nowhere it shouldn't be.
    code, out, _ = vm_sh(f"grep -rlF {CANARY} /opt/data /opt/browser 2>/dev/null | head -5")
    check("canary: in no file on the data or browser volume", code != 0 or not out.strip(), out.strip())
    for name, argv in {"koala logs": ["logs", VM], "koala inspect --json": ["inspect", VM, "--json"]}.items():
        _, out, err = koala(*argv, log="canary.log")
        check(f"canary: not in {name}", CANARY not in out + err)
    leaked = [p.name for p in EVIDENCE.rglob("*") if p.is_file() and PRIV not in p.parents
              and CANARY in p.read_text(errors="ignore")]
    check("canary: in no evidence file (command output, plans, logs, capture)", not leaked, ", ".join(leaked))
    return before


# --- Phase: cleanup ----------------------------------------------------------

def phase_cleanup(before):
    koala("stop", VM, "--wait")
    koala("rm", VM, "--wait")
    for v in NAMES["volumes"]:
        koala("volume", "rm", v)
    koala("policy", "rm", NAMES["policy"])
    koala("credential", "rm", NAMES["credential"])
    for s in NAMES["secrets"]:
        koala("secret", "rm", s)
    for _ in range(60):  # volume rm returns while the deletion is pending
        if not any(VM in l for l in koala("volume", "list", log="state.log")[1].splitlines()):
            break
        time.sleep(2)
    after = state_snapshot()
    (EVIDENCE / "after.json").write_text(json.dumps(after, indent=1))
    if before:
        check("cleanup: the user's VMs, volumes and policies are as before",
              all(user_rows(after[k]) == user_rows(before[k]) for k in ("vms", "volumes", "policies")))
        check("cleanup: none of the run's VM, volumes, policy, credential or secrets is left",
              not any(VM in r for k in ("vms", "volumes", "policies") for r in after[k]) and not any(after["ours"].values()))
        new = sorted(set(after["transfers"]) - set(before["transfers"]))
        check("cleanup: no new records in the user's cli-transfers", not new, ", ".join(new))
    pid = EVIDENCE / "proxy.pid"
    if pid.exists():
        subprocess.run(["kill", pid.read_text()], capture_output=True)


before = None
if args.phase in ("all", "static"):
    phase_static()
if args.phase in ("all", "live"):
    before = phase_live()
if args.phase == "cleanup" or (args.phase == "all" and not args.keep):
    if before is None and (EVIDENCE / "before.json").exists():
        before = json.loads((EVIDENCE / "before.json").read_text())
    phase_cleanup(before)
print(f"RESULT {sum(results)}/{len(results)} passed" + ("" if all(results) else f", {len(results) - sum(results)} FAILED"))
sys.exit(0 if all(results) else 1)
