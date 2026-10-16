#!/usr/bin/env python3
"""B01B2 validator (see test-b01b2.sh).

  validate_b01b2.py scan EVIDENCE KEYDIR ROOTS RT PS_FILE CRASH_LIST > canary-scan.json
  validate_b01b2.py check EVIDENCE

`scan` runs while the login-keychain canaries still exist and records names,
sizes and counts only. Every file is scanned, the upstream capture included:
the stand-in writes the keys there as <KEY:name>. `check` asserts the
acceptance criteria from the evidence alone."""
import base64
import json
import os
import re
import sys
import time

mode, E = sys.argv[1], sys.argv[2]
NAMES = ("telegram", "telegram-odd", "slack-bot", "slack-app", "discord")
SAFE = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:")
ALNUM = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")


def encoded(key, keep):
    return b"".join(bytes([b]) if b in keep else b"%%%02X" % b for b in key)


def scan():
    keydir, roots, rt, ps_file, crash_list = sys.argv[3:8]
    forms = {}
    for name in NAMES:
        key = open(os.path.join(keydir, name), "rb").read().strip()
        for kind, value in (("raw", key), ("base64", base64.b64encode(key)), ("hex", key.hex().encode()),
                            ("path", encoded(key, SAFE)), ("query", encoded(key, ALNUM))):
            forms[f"{name}/{kind}"] = value
    overlap = max(len(f) for f in forms.values())
    hits, files, total = [], 0, 0

    def scan_file(path, label):
        nonlocal files, total
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as handle:
                tail = b""
                while True:
                    chunk = handle.read(8 << 20)
                    if not chunk:
                        break
                    window = tail + chunk
                    hits.extend({"file": label, "form": n} for n, f in forms.items() if f in window)
                    tail = window[-overlap:]
        except OSError:
            return
        files += 1
        total += size

    for base in (E, roots, rt):
        for directory, _, names in os.walk(base):
            for name in names:
                path = os.path.join(directory, name)
                if not os.path.islink(path):
                    scan_file(path, os.path.relpath(path, os.path.dirname(base)))
    scan_file(ps_file, "host-ps-arguments")
    for path in [line.strip() for line in open(crash_list) if line.strip()]:
        scan_file(path, "crash:" + os.path.basename(path))
    hits = [dict(t) for t in {tuple(sorted(h.items())) for h in hits}]
    json.dump({"scannedFiles": files, "scannedBytes": total, "forms": sorted(forms), "hits": hits}, sys.stdout, indent=1)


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


def case(name, where="cases"):
    return read(where, f"{name}.exit").strip(), read(where, f"{name}.out") + read(where, f"{name}.err")


def ok(name, where="cases"):
    return case(name, where)[0] == "0"


def load(text, default):
    try:
        return json.loads(text)
    except ValueError:
        return default


TAG = read("tag.txt").strip()
B = "broker.koala.internal"
upstream = [json.loads(l) for l in read("broker", "upstream-capture.jsonl").splitlines() if l.strip()]
audit = [load(l, {}) for l in read("broker", "audit.jsonl").splitlines() if l.strip()]
scan_result = load(read("canary-scan.json"), {})
journeys = load(read("guest", "journeys.out"), {})

# --- AC4: the templates, as the real koala lists and renders them.
templates = {t.get("name"): t for t in load(read("cases", "policy-templates-json.out"), {}).get("templates", [])}
check({"openai", "anthropic", "telegram", "slack", "discord"} <= set(templates),
      "policy templates lists the model and chat templates (later tasks add more)", str(sorted(templates)))
check({n: templates.get(n, {}).get("scheme") for n in ("telegram", "slack", "discord")}
      == {"telegram": "path", "slack": "bearer", "discord": "authorization"}, "the chat templates' schemes")
listing = read("cases", "policy-templates.out")
# W16's table names them shortly (`URL path`, `Authorization`); B01B2's listing named them in full.
check(("key in the URL path" in listing and "key in the Authorization header" in listing)
      or (re.search(r"^telegram\s.*\sURL path\s", listing, re.M) and re.search(r"^discord\s.*\sAuthorization\s", listing, re.M)),
      "the listing names how keys go")
for name in ("tg", "tgodd", "slack", "slackapp", "discord"):
    reply = load(read("cases", f"policy-create-{name}.out"), {})
    check(ok(f"policy-create-{name}") and reply.get("credentialStored") is True and reply.get("loaded") is True,
          f"policy create b01b2-{name}: key stored, policy loaded", case(f"policy-create-{name}")[1][-300:])
stored = read("cases", "policy-inspect-tg-json.out")
check(ok("policy-print-tg") and stored and stored == read("cases", "policy-print-tg.out"),
      "the stored telegram policy equals --print")
tg_policy = load(stored, {})
check(tg_policy.get("auth") == {"scheme": "path", "credential": f"b01b2-{TAG}-telegram"}
      and any(r.get("path") == "/file/bot{credential}/{folder}/{file}" for r in tg_policy.get("rules", [])),
      "the telegram policy: path scheme, the run's key, the files group")
check("sent in the URL path, at {credential}" in read("cases", "policy-inspect-tg.out"), "policy inspect: the path scheme")
check("sent as Authorization: Bot" in read("cases", "policy-inspect-discord.out"), "policy inspect: the authorization scheme")
check(all(n in read("cases", "policy-list.out") for n in ("telegram v1", "slack v1", "discord v1")), "policy list: the templates")
keys_during = read("keychain-during.txt").split("\n")
check(all(f"{n} present" in keys_during for n in NAMES), "all five canaries were in the login keychain during the run")

# --- The VM: internet off, five grants, the libraries installed with no network.
spec = load(read("cases", "inspect-created.out"), {}).get("spec", {})
network = spec.get("network", {})
check(network.get("internet") is False and [a.get("name") for a in network.get("allow", [])]
      == ["tgodd", "tg", "slackapp", "slack", "discord"] and not spec.get("secrets"),
      "the VM: internet off, no secrets, five broker grants", json.dumps(network)[:300])
check(ok("create") and ok("start"), "the VM was created and started", (case("create")[1] + case("start")[1])[-300:])
check("exit=0" not in read("guest", "internet-off.out") and "exit=" in read("guest", "internet-off.out"),
      "no direct way out: wget https://example.com fails", read("guest", "internet-off.out")[-200:])
pip = case("pip-install", "guest")
installed = pip[1].lower().replace("_", "-")
check(pip[0] == "0" and "python-telegram-bot-22.8" in installed and "slack-sdk-3.45.0" in installed,
      "pip installed the pinned wheels from the share, with no index", pip[1][-300:])
env = dict(line.split("=", 1) for line in read("guest", "env.out").splitlines() if "=" in line)
check(env == {"TELEGRAM_BOT_TOKEN": "0:koala-brokered", "TELEGRAM_BASE_URL": f"http://tg.{B}/bot",
              "TELEGRAM_BASE_FILE_URL": f"http://tg.{B}/file/bot", "SLACK_BOT_TOKEN": "xoxb-koala-brokered",
              "SLACK_API_URL": f"http://slack.{B}/api/", "DISCORD_BOT_TOKEN": "koala-brokered",
              "DISCORD_API_URL": f"http://discord.{B}/api/v10"},
      "the guest has placeholders and base URLs only; the later grants' values win", json.dumps(env))

# --- AC5: the unmodified libraries' journeys.
telegram = journeys.get("telegram", {})
check(telegram.get("received") == f"hello {TAG}" and telegram.get("replied") == f"echo: hello {TAG}",
      "python-telegram-bot polled, received the message and replied", json.dumps(telegram)[:300])
check(telegram.get("file") == f"koala file content {TAG}\n" and telegram.get("username") == "koala_b01b2_bot",
      "python-telegram-bot fetched getMe and downloaded the file", json.dumps(telegram)[:300])
slack = journeys.get("slack", {})
check(slack == {"userId": "U-B01B2", "posted": f"hello slack {TAG}", "history": 1},
      "slack_sdk: auth.test, chat.postMessage, conversations.history", json.dumps(slack)[:300])
check(str(journeys.get("slackSocketMode", {}).get("wssUrl", "")).startswith(f"wss://wss-primary.slack.com/link/?ticket=t-{TAG}"),
      "Socket Mode's apps.connections.open, with the app-level key, through the second grant",
      json.dumps(journeys.get("slackSocketMode"))[:300])


def status(name):
    entry = journeys.get(name, {})
    body = load(entry.get("body") or "{}", {})
    code = body.get("error", {}).get("code") if isinstance(body, dict) and isinstance(body.get("error"), dict) else None
    return entry.get("status"), code, entry


for name, want in (("tgRefusedMethod", (403, "not_allowed")), ("tgWrongPrefix", (403, "not_allowed")),
                   ("tgNoPlaceholder", (403, "not_allowed")), ("tgEncodedSlash", (400, "bad_target")),
                   ("tgFileOutsideFolder", (400, "bad_target")), ("tgReflect", (502, "credential_reflected")),
                   ("tgOddReflect", (502, "credential_reflected")), ("slackRefused", (403, "not_allowed")),
                   ("discordRefused", (403, "not_allowed")), ("discordParamAt", (403, "not_allowed"))):
    got = status(name)
    check(got[:2] == want, f"{name}: {want[0]} {want[1]} from koala-broker", json.dumps(got[2])[:300])
for name, needle in (("tgOddGetMe", "koala_b01b2_bot"), ("slackListGet", '"C42"'), ("discordMe", "koala-b01b2"),
                     ("discordPost", f"hello discord {TAG}"), ("discordRead", "earlier")):
    got = journeys.get(name, {})
    check(got.get("status") == 200 and needle in (got.get("body") or ""), f"{name}: 200 through the broker",
          json.dumps(got)[:300])

# --- The upstream leg: the right key in the right place, every time.
check(upstream and all(r.get("key") for r in upstream), "every upstream request carried one of the run's keys",
      str([(r.get("service"), r.get("route"), r.get("segment")) for r in upstream if not r.get("key")][:5]))
check(not any("segment" in r for r in upstream), "no placeholder ever reached the upstream")


def routes(service, key=None):
    return [r.get("route") for r in upstream if r.get("service") == service and (key is None or r.get("key") == key)]


tg_routes = routes("telegram", "telegram")
check(all(m in tg_routes for m in ("getMe", "deleteWebhook", "getUpdates", "sendMessage", "getFile", "documents/file_1.txt")),
      "Telegram: the key in the path for getMe, deleteWebhook, getUpdates, sendMessage, getFile and the download",
      str(sorted(set(tg_routes))))
check(routes("telegram", "telegram-odd") == ["getMe", "sendMessage"],
      "Telegram, a key that needs encoding: it arrived, percent-encoded, as the key", str(routes("telegram", "telegram-odd")))
check(sum(1 for r in upstream if r.get("reflected")) == 2, "both reflections were answered upstream (and refused by the broker)")
check(not any(r.get("route") in ("banChatMember", "admin.users.list", "guilds/1", "channels/@me") for r in upstream)
      and not any(r.get("path", "").startswith("/xbot") for r in upstream),
      "requests outside the policies never reached the upstream")
reply = next((r for r in upstream if r.get("route") == "sendMessage" and r.get("fields", {}).get("text") == f"echo: hello {TAG}"), {})
check(reply.get("contentType", "").startswith("application/x-www-form-urlencoded")
      and "python-telegram-bot" in (reply.get("userAgent") or ""), "python-telegram-bot's own form body and User-Agent arrived",
      json.dumps(reply)[:300])
slack_up = [r for r in upstream if r.get("service") == "slack"]
check(slack_up and all(r.get("authorizationScheme") == "Bearer" for r in slack_up)
      and [r.get("route") for r in slack_up if r.get("key") == "slack-app"] == ["apps.connections.open"]
      and all(r.get("key") == "slack-bot" for r in slack_up if r.get("route") != "apps.connections.open"),
      "Slack: Bearer with the bot key, and the app-level key only for apps.connections.open")
listed = next((r for r in slack_up if r.get("method") == "GET" and r.get("route") == "conversations.list"), {})
check(listed.get("query") == "types=public_channel,private_channel&limit=5", "Slack: a GET with a comma in its query value",
      json.dumps(listed)[:200])
discord_up = [r for r in upstream if r.get("service") == "discord"]
check(discord_up and all(r.get("authorizationScheme") == "Bot" and r.get("key") == "discord" for r in discord_up)
      and {r.get("route") for r in discord_up} == {"users/@me", "channels/777/messages"},
      "Discord: Authorization: Bot with the key, for @me and the channel's messages")

# --- Records: rule templates, never paths or placeholders.
requests = [a for a in audit if a.get("event") == "request"]
rules = {a.get("rule") for a in requests}
check({"/bot{credential}/getMe", "/file/bot{credential}/{folder}/{file}", "/api/v10/users/@me"} <= rules,
      "the audit log records rule templates", str(sorted(r for r in rules if r))[:300])
check(sum(1 for a in requests if a.get("outcome") == "credential_reflected") == 2, "the audit log records both reflections")
raw_audit = read("broker", "audit.jsonl") + read("broker", "broker.stderr.log")
check("koala-brokered" not in raw_audit and "/bot0:" not in raw_audit and "xbot" not in raw_audit,
      "the broker's audit log and stderr hold no request path or placeholder")
check(scan_result.get("scannedFiles", 0) > 0 and len(scan_result.get("forms", [])) == 25 and scan_result.get("hits") == [],
      f"no canary form (5 keys x raw, base64, hex, path, query) in {scan_result.get('scannedFiles', 0)} files: "
      "evidence (the capture included), roots, VM state, host ps, crash reports", str(scan_result.get("hits"))[:300])
check("<KEY:telegram>" in read("broker", "upstream-capture.jsonl"), "the capture records keys as markers")

# --- Teardown.
check(all(ok(f"policy-rm-b01b2-{n}") for n in ("tg", "tgodd", "slack", "slackapp", "discord"))
      and all(ok(f"credential-rm-{n}") for n in NAMES), "policies and credentials removed")
check(all(f"{n} absent" in read("keychain-after-rm.txt").split("\n") for n in NAMES)
      and all(f"{n} absent" in read("keychain-after.txt").split("\n") for n in NAMES),
      "every login-keychain canary is gone (after rm, and after the cleanup trap)")
waited = int(read("exit-wait-halfseconds.txt").strip() or 0) / 2
check(read("workers-final.txt").strip() == "" and read("broker", "pids-final.txt").strip() == "",
      f"no worker or broker remains ({waited:.1f} s after the manager stopped)")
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
