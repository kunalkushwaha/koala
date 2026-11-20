#!/usr/bin/env python3
"""B01A3 validator (see test-b01a3.sh).

  CANARY_FILE=... validate_b01a3.py scan EVIDENCE ROOTS RT PS_FILE CRASH_LIST > canary-scan.json
  validate_b01a3.py check EVIDENCE

`scan` runs while the login-keychain canary still exists and records names,
sizes and counts only. `check` asserts the acceptance criteria from the
evidence alone."""
import base64
import json
import os
import re
import sys
import time

mode, E = sys.argv[1], sys.argv[2]


def scan():
    roots, rt, ps_file, crash_list = sys.argv[3:7]
    canary = open(os.environ["CANARY_FILE"]).read().strip().encode()
    forms = {"raw": canary, "base64": base64.b64encode(canary), "hex": canary.hex().encode()}
    overlap = max(len(f) for f in forms.values())
    capture_name = os.path.join(E, "broker", "upstream-capture.jsonl")
    hits, files, total, large = [], 0, 0, []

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
        if size >= 64 << 20:
            large.append({"file": label, "bytes": size})

    for base in (E, roots, rt):
        for directory, _, names in os.walk(base):
            for name in names:
                path = os.path.join(directory, name)
                if path == capture_name or os.path.islink(path):
                    continue
                scan_file(path, os.path.relpath(path, os.path.dirname(base)))
    scan_file(ps_file, "host-ps-arguments")
    for path in [line.strip() for line in open(crash_list) if line.strip()]:
        scan_file(path, "crash:" + os.path.basename(path))
    hits = [dict(t) for t in {tuple(sorted(h.items())) for h in hits}]
    requests, auth_ok, stray = 0, True, []
    for line in open(capture_name, "rb"):
        record = json.loads(line)
        headers = {k.lower(): v for k, v in record.get("headers", {}).items()}
        requests += 1
        auth_ok &= headers.get("authorization", "").encode() == b"Bearer " + canary
        rest = dict(record)
        rest["headers"] = {k: v for k, v in rest.get("headers", {}).items() if k.lower() != "authorization"}
        if any(f in json.dumps(rest).encode() for f in forms.values()):
            stray.append(record.get("path"))
    json.dump({"scannedFiles": files, "scannedBytes": total, "largeFiles": sorted(large, key=lambda x: -x["bytes"]),
               "hits": hits, "upstreamRequests": requests, "upstreamAuthorizationIsCredential": auth_ok,
               "upstreamStray": stray}, sys.stdout, indent=1)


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


def reply(name):
    """The gateway's HTTP status and its answer's text."""
    try:
        body = json.loads(read("cases", f"{name}.out"))
        text = body["choices"][0]["message"]["content"]
    except (ValueError, KeyError, IndexError, TypeError):
        text = read("cases", f"{name}.out")[:300]
    return read("cases", f"{name}.http").strip(), text or ""


mark_cli, mark_api, tool_token = (read("markers.txt").split() + ["?", "?", "?"])[:3]
subs = json.loads(read("guide-substitutions.json") or "{}")
try:
    spec = json.loads(read("cases", "inspect-created.out") or "{}").get("spec", {})  # W11: what the flags made
except ValueError:
    spec = {}
upstream = [json.loads(l) for l in read("broker", "upstream-capture.jsonl").splitlines() if l.strip()]
scan_result = json.loads(read("canary-scan.json") or "{}")
model = subs.get("model")
# W14: the page's quick way (`koala create hermes --template hermes`) or its steps.
template_mode = read("mode.txt").strip() == "template"
print(f"mode: {'template' if template_mode else 'guide'}")

# --- The inputs are the page's.
check(set(subs.get("substitutions", {})) <= {"image.reference", "publish.hostPort", "policyCreate.appended",
                                             "templateCreate.appended"}
      and len(subs.get("configSetLines", [])) == 4 and subs.get("policyCreateLine", "").startswith("koala policy create ")
      and subs.get("vmCreateLine", "").startswith("koala create hermes ")
      and subs.get("templateCreateLine") == "koala create hermes --template hermes",
      "the VM create command, the policy create line and the config lines are the page's, with only the recorded substitutions",
      str(subs))
check(spec.get("network", {}).get("internet") is False and spec.get("secrets") == []
      and "user" not in spec.get("process", {})
      and [g.get("kind") for g in spec.get("network", {}).get("allow", [])] == ["broker"],
      "the VM has internet off, no secrets, no process.user and one broker grant")
setup_steps = (("policy-templates", "policy-print", "template-list", "template-inspect", "template-create", "inspect-created")
               if template_mode else
               ("policy-templates", "policy-print", "policy-create", "volume-create", "create", "inspect-created"))
for name in setup_steps:
    check(ok(name), f"setup: {name} succeeds", case(name)[1][-300:])

# --- B01B1: the policy comes from the built-in template.
try:
    templates = {t["name"]: t for t in json.loads(read("cases", "policy-templates.out"))["templates"]}
except (ValueError, KeyError, TypeError):
    templates = {}
check({"openai", "anthropic"} <= set(templates) and templates["openai"]["defaultGroups"] == ["chat", "models"],
      "B01B1 `policy templates` lists the built-in openai and anthropic templates, among others", str(list(templates)))
try:
    created = json.loads(read("cases", "policy-create.out"))
except ValueError:
    created = {}
if not template_mode:
    check(created.get("credentialStored") is True and created.get("template") == {"name": "openai", "version": 2,
                                                                                 "groups": ["chat", "models"]},
          "B01B1 `policy create` stored the key from stdin and the policy from openai v2 (chat, models)", str(created))
stored = read("cases", "policy-inspect.out")
check(stored and stored == read("cases", "policy-print.out"),
      "B01B1 the stored policy is byte for byte what the page's `policy create --print` renders"
      + (" (W14: the template made it)" if template_mode else ""))
try:
    policy_doc = json.loads(stored)
except ValueError:
    policy_doc = {}
check(policy_doc.get("body", {}).get("fieldAllow") == {"model": [model]}
      and [r["path"] for r in policy_doc.get("rules", [])] == ["/v1/chat/completions", "/v1/models", "/v1/models/{model}"]
      and policy_doc.get("version") == 2 and policy_doc.get("keys", {}).get("api", "").startswith("b01a3-")
      and {"header": "authorization", "value": "Bearer {key:api}"} in policy_doc.get("add", []),
      "B01B1 the policy has the template's chat and model rules, the page's model pin and the run's credential",
      stored[:300])
human = read("cases", "policy-inspect-human.out")
check(ok("policy-inspect-human") and all(text in human for text in (
          "  template   openai v2 (groups: chat, models)", "  allows     POST /v1/chat/completions",
          f"  models     {model}", "  state      enabled")),
      "B01B1 `policy inspect` describes the policy in words", human[:400])
check(case("policy-create-again")[0] == "1" and "exists; use --replace" in case("policy-create-again")[1],
      "B01B1 creating it again is refused without --replace", case("policy-create-again")[1][-200:])
check(re.search(r"^hermes-openai\s+enabled\s+openai v2$", read("cases", "policy-list.out"), re.M) is not None,
      "B01B1 `policy list` shows the template", read("cases", "policy-list.out"))
listed = [p for p in json.loads(read("cases", "policy-list-json.out") or '{"policies": []}')["policies"]
          if p.get("name") == "hermes-openai"]
check(listed and listed[0].get("template") == {"name": "openai", "version": 2, "groups": ["chat", "models"]},
      "B01B1 the manager's list reply carries the template", str(listed))
check(ok("policy-upgrade") and "is up to date (openai v2)" in case("policy-upgrade")[1],
      "B01B1 `policy upgrade` reports the policy up to date", case("policy-upgrade")[1][-200:])

# --- AC4: M3 on the real image.
if template_mode:
    began, ended = read("cases", "template-create.began").strip(), read("cases", "template-create.ended").strip()
    check(ok("template-create"), f"AC4 the template's VM starts with the image's `root` (the whole template run, with the "
          f"fetch, the setup and the restart: {int(ended or 0) - int(began or 0)} s)", case("template-create")[1][-400:])
else:
    began, ended = read("cases", "start-1.began").strip(), read("cases", "start-1.ended").strip()
    check(ok("start-1"), f"AC4 the VM starts with the image's `root` (first start, with the fetch: "
          f"{int(ended or 0) - int(began or 0)} s)", case("start-1")[1][-400:])
check(read("guest", "whoami.out").split() == ["root", "HOME=/root"],
      "AC4 `koala exec` runs as the image's root with HOME=/root", read("guest", "whoami.out"))
check(read("guest", "whoami-hermes.out").split() == ["hermes", "HOME=/opt/data"],
      "AC4 `--user hermes` resolves the name and gets HOME=/opt/data", case("whoami-hermes", "guest")[1])
if template_mode:
    values = read("guest", "config-values.out")
    # Hermes writes some values quoted (`provider: "custom"`).
    check(all(re.search(rf'^\s*{key}: "?{re.escape(value)}"?\s*$', values, re.M) for key, value in (
              ("provider", "custom"), ("base_url", "http://openai.broker.koala.internal/v1"), ("default", model),
              ("api_key", "koala-brokered"))),
          "W14 the template's setup set Hermes's model to the broker, as the page's four lines do", values)
else:
    check(all(ok(f"config-set-{n}") and "Set model." in case(f"config-set-{n}")[1] for n in range(1, 5)),
          "AC4 the page's four `hermes config set` lines work with no --user or --env HOME",
          str([case(f"config-set-{n}")[1][-120:] for n in range(1, 5)]))
check(read("guest", "config-owner.out").split()[:2] == ["hermes", "hermes"],
      "AC4 the image's `hermes` command switched to its user: config.yaml is owned by hermes",
      read("guest", "config-owner.out"))

# --- AC1: Hermes works through the broker, internet off.
health = read("cases", "health-2.out")
check('"status": "ok"' in health, f"AC1 the gateway is healthy after the restart "
      f"({read('cases', 'health-2.seconds').strip()} s): {health.strip()}", health)
if not template_mode:
    status, text = reply("before-config")
    check(status == "200" and "HTTP 403" in text and '"code":"not_allowed","source":"koala-broker"' in text,
          "troubleshooting row: before the config lines, the broker refuses Hermes's own guess (not_allowed)", text[:300])
other = case("chat-q-other-model")[1]
check("field_not_allowed" in other and "koala-broker" in other,
      "troubleshooting row: through Hermes, a model outside fieldAllow is refused (field_not_allowed)", other[-300:])
check(ok("chat-q-page") and "Stand-in model reply to: Hello" in case("chat-q-page")[1],
      "AC1 the page's `hermes chat -q \"Hello\"` is answered by the model", case("chat-q-page")[1][-300:])
check(ok("chat-q") and f"Stand-in model reply to: Hello {mark_cli}" in case("chat-q")[1],
      "AC1 `hermes chat -q` with the run's marker is answered by the model", case("chat-q")[1][-300:])
status, text = reply("api-page")
check(status == "200" and text.startswith("Stand-in model reply to: Hello"),
      "AC1 the page's gateway request from the Mac is answered by the model", f"{status} {text[:200]}")
status, text = reply("api-marker")
check(status == "200" and mark_api in text, "AC1 a gateway request with the run's marker comes back",
      f"{status} {text[:200]}")
status, text = reply("api-tool")
check(status == "200" and f"koala-tool-ran {tool_token} uid=10000" in text,
      "AC1 a tool call runs in the VM as uid 10000 and its output returns through the model", f"{status} {text[:300]}")
check(read("guest", "tool-file.out").split() == ["koala-tool-ran", tool_token, "uid=10000", "hermes"],
      "AC1 the tool's file is in the guest, written by hermes", read("guest", "tool-file.out"))
check(reply("api-no-key")[0] == "401", "a gateway request without the key gets 401", reply("api-no-key")[0])
posts = [r for r in upstream if r.get("method") == "POST"]
check(any(r.get("method") == "GET" and r.get("path") == "/v1/models" for r in upstream)
      and any(r.get("stream") for r in posts) and any("tool" in r.get("roles", []) for r in posts)
      and posts and all(r.get("model") == model and r.get("path") == "/v1/chat/completions" for r in posts),
      f"AC1 the upstream saw Hermes's models probe, streaming chat and the tool round trip, all for {model} "
      f"({len(upstream)} requests)", str([(r.get('method'), r.get('path'), r.get('model')) for r in upstream][:12]))

# --- AC2: the canary is only on the upstream TLS leg.
check(scan_result.get("hits") == [] and scan_result.get("scannedFiles", 0) > 0,
      f"AC2 the canary is in none of {scan_result.get('scannedFiles')} files, "
      f"{scan_result.get('scannedBytes', 0) / 2**30:.1f} GiB logical (evidence, state roots, runtime root, ps, crash reports)",
      str(scan_result.get("hits")))
large = [f["file"] for f in scan_result.get("largeFiles", [])]
check(any(re.search(r"storage/vms/[^/]+/writable\.ext4$", f) for f in large)
      and any(re.search(r"storage/volumes/[^/]+/data\.ext4$", f) for f in large)
      and any("artifacts/prepared/" in f for f in large),
      "AC2 the scan read the VM's disk, the hermes-data volume and the prepared image", str(large))
check(scan_result.get("upstreamAuthorizationIsCredential") is True and scan_result.get("upstreamRequests") == len(upstream) > 0
      and scan_result.get("upstreamStray") == [],
      f"AC2 all {len(upstream)} upstream requests carry the canary as Authorization, and only there",
      str({k: scan_result.get(k) for k in ("upstreamRequests", "upstreamAuthorizationIsCredential", "upstreamStray")}))
check(read("guest", "env.out").split() == ["OPENAI_API_KEY=koala-brokered",
                                           "OPENAI_BASE_URL=http://openai.broker.koala.internal/v1"],
      "AC2 the guest sees only the placeholder key and the broker's address", read("guest", "env.out"))
try:
    pcap = open(os.path.join(E, "guest", "hermes-eth0.pcap"), "rb").read()
except OSError:
    pcap = b""
check(len(pcap) > 24 and mark_cli.encode() in pcap and mark_api.encode() in pcap
      and b"POST /v1/chat/completions" in pcap and b"Host: openai.broker.koala.internal" in pcap,
      f"AC2 the guest NIC capture ({len(pcap)} bytes) holds both markers and the requests to the broker",
      case("cp-capture")[1][-200:])
check(b"Bearer koala-brokered" in pcap, "AC2 on the guest leg, Hermes sent only the placeholder key")

# --- AC3: internet off; the grant is the only way out, and it is narrow.
lines = [l for l in read("guest", "internet-off.out").splitlines() if " exit=" in l]
check(len(lines) == 4 and all(not l.endswith(" exit=0") for l in lines),
      "AC3 from the guest, direct HTTPS fails: a public name, a public address, the provider's host, "
      "and the stand-in's port on the gateway", read("guest", "internet-off.out"))
refused = {n: read("guest", f"refuse-{n}.out").strip() for n in ("model", "path")}
check(all(re.fullmatch(r"http=4\d\d", v) for v in refused.values()),
      f"AC3 through the grant, another model and another path are refused: {refused}", str(refused))
check(not any(r.get("model") == "other-model" or r.get("path") != "/v1/chat/completions" and r.get("method") == "POST"
              for r in upstream), "AC3 no refused request reached the upstream")

# --- W11: the VM from the page's flags, and `koala edit`.
process = spec.get("process", {})
network = spec.get("network", {})
publish = (network.get("publish") or [{}])[0]
check(spec.get("mode") == "service" and spec.get("profile") == "lean"
      and spec.get("resources") == {"vcpus": 2, "memoryMiB": 2048, "diskMiB": 6144}
      and process.get("arguments") == ["gateway", "run"]
      and process.get("environment") == {"API_SERVER_ENABLED": "true", "API_SERVER_HOST": "0.0.0.0"}
      and network.get("internet") is False and network.get("allow") == [{"kind": "broker", "name": "openai", "policy": "hermes-openai"}]
      and publish.get("guestPort") == 8642 and publish.get("hostAddress") == "127.0.0.1"
      and spec.get("volumes") == [{"name": "hermes-data", "destination": "/opt/data", "readOnly": False}],
      "W11 the page's `koala create hermes` flags made the spec the page's JSON used to give", json.dumps(spec)[:600])
created = case("template-create" if template_mode else "create")[1]
check(all(line in created for line in ("internet off", "broker openai -> policy hermes-openai", "volume hermes-data -> /opt/data (rw)",
                                       f"publish tcp 127.0.0.1:{publish.get('hostPort')} -> 8642 (loopback)")),
      "W11 `create` printed the VM's whole reach first", created[-400:])
check(case("edit-running")[0] == "1" and "is Running; stop it first" in case("edit-running")[1],
      "W11 `edit` refuses a running VM before opening an editor", case("edit-running")[1][-200:])
check(ok("edit-unchanged") and "no change" in case("edit-unchanged")[1], "W11 `edit` with no change says so",
      case("edit-unchanged")[1][-200:])
kept = read("cases", "edit-invalid-kept.txt").split()
check(case("edit-invalid")[0] == "1" and "koala: invalid:" in case("edit-invalid")[1] and kept == ["600", "700"],
      "W11 an invalid edit is refused and kept, in a private file", case("edit-invalid")[1][-300:] + str(kept))
online, back = case("edit-online")[1], case("edit-back")[1]
check(ok("edit-online") and "internet on" in online and "broker openai" not in online,
      "W11 the page's keys-in-the-VM edit turns internet on and drops the grant", online[-300:])
check(ok("edit-back") and "internet off" in back and "broker openai -> policy hermes-openai" in back,
      "W11 an edit back restores the grant", back[-300:])

# --- W14: the template: refusals, the plan, labels, a failing setup, and a re-run.
if template_mode:
    printed = json.loads(read("cases", "policy-print.out") or "{}")
    account = printed.get("auth", {}).get("credential", "?")
    origin = printed.get("upstream", {}).get("origin", "?")
    try:
        listed_templates = json.loads(read("cases", "template-list.out"))["templates"]
    except (ValueError, KeyError):
        listed_templates = []
    check({"name": "hermes", "version": 1} in [{k: t.get(k) for k in ("name", "version")} for t in listed_templates],
          "W14 `template list` has hermes v1", str(listed_templates))
    inspect_text = read("cases", "template-inspect.out")
    check(all(text in inspect_text for text in ("Parameters (set with --set NAME=VALUE):",
                                                "koala create hermes --template hermes makes:",
                                                "runs in the VM: hermes config set model.default gpt-4.1-mini",
                                                "then restarts the VM")),
          "W14 `template inspect hermes` shows the parameters and what it makes", inspect_text[:600])
    no_yes = case("template-no-yes")[1]
    check(case("template-no-yes")[0] == "1" and "It will make:" in no_yes
          and "no terminal to confirm on; add --yes" in no_yes and "nothing was changed" in no_yes,
          "W14 without --yes or a terminal, it shows the plan and refuses", no_yes[-400:])
    answered = read("cases", "template-answer-no.out")
    check(read("cases", "template-answer-no.exit").strip() == "1" and "It will make:" in answered
          and "Continue? [y/N]" in answered and "koala: nothing was changed" in answered,
          "W14 on a terminal, it shows the plan and asks; answering n changes nothing", answered[-400:])
    check(case("template-bad-set")[0] == "2" and "--set port: port is an integer" in case("template-bad-set")[1],
          "W14 a bad integer parameter is a usage error", case("template-bad-set")[1][-200:])
    check(case("template-unknown-set")[0] == "2" and "has no parameter surprise" in case("template-unknown-set")[1],
          "W14 an unknown parameter is a usage error", case("template-unknown-set")[1][-200:])
    try:
        after = (json.loads(read("cases", "list-after-refusals.out"))["items"],
                 json.loads(read("cases", "volumes-after-refusals.out"))["items"],
                 [p["name"] for p in json.loads(read("cases", "policies-after-refusals.out"))["policies"]])
    except (ValueError, KeyError, TypeError):
        after = None
    check(after == ([], [], []) and case("credential-after-refusals")[0] != "0",
          "W14 the refusals changed nothing: no VM, volume, policy or key", str(after) + case("credential-after-refusals")[1][-200:])
    out, err = read("cases", "template-create.out"), read("cases", "template-create.err")
    port = str((spec.get("network", {}).get("publish") or [{}])[0].get("hostPort", ""))
    check(out.splitlines()[:1] == ["hermes is running (template hermes v1)"]
          and f"The gateway's API is on http://127.0.0.1:{port}; check it with: curl -s http://127.0.0.1:{port}/health" in out
          and "Ask Hermes: koala exec hermes -- hermes chat -q \"Hello\"" in out,
          "W14 the run ends with `hermes is running` and the template's notes", out[-500:])
    check(all(text in err for text in (
              "Template hermes v1 (built in):", f"credential {account}: set from stdin",
              f"policy hermes-openai: openai v2, {origin}, models {model}, key {account}",
              "volume hermes-data: 2048 MiB, new", "runs in the VM: hermes config set model.provider custom",
              "runs in the VM: hermes config set model.api_key koala-brokered", "then restarts the VM",
              "waiting until the VM is ready", "restarting VM hermes")),
          "W14 the plan names the key, policy, volume, setup and restart, and the run does them", err[-900:])
    labels = spec.get("labels", {})
    check(labels == {"koala.dev/template": "hermes", "koala.dev/template-version": "1", "koala.dev/template-source": "built-in"},
          "W14 the VM's labels name the template", str(labels))
    check(case("template-create-again")[0] == "1"
          and "a VM named hermes exists; nothing was changed" in case("template-create-again")[1],
          "W14 running it again refuses: the VM exists", case("template-create-again")[1][-200:])
    differs = case("template-policy-differs")[1]
    try:
        names_after = [i.get("name") for i in json.loads(read("cases", "list-after-differs.out"))["items"]]
        volumes_after = [i.get("name") for i in json.loads(read("cases", "volumes-after-differs.out"))["items"]]
    except (ValueError, KeyError, TypeError):
        names_after = volumes_after = ["?"]
    check(ok("diff-policy") and case("template-policy-differs")[0] == "1"
          and "policy w14-diff-openai exists and differs" in differs and "w14-diff" not in names_after
          and "w14-diff-data" not in volumes_after and ok("diff-policy-rm"),
          "W14 a stored policy that differs is refused, and nothing is made", differs[-300:] + str(names_after + volumes_after))
    foreign = case("template-foreign")[1]
    try:
        foreign_after = [i.get("name") for i in json.loads(read("cases", "list-after-foreign.out"))["items"]]
    except (ValueError, KeyError, TypeError):
        foreign_after = ["?"]
    check(case("template-foreign")[0] == "1" and "This template is not one of koala's" in foreign
          and "policy hermes-openai: yours, not made by this template (the VM can use its key)" in foreign
          and "volume hermes-data: yours, not made by this template (the VM gets its data)" in foreign
          and "nothing was changed" in foreign and "w14-foreign" not in foreign_after,
          "W14 a template file's plan names the policy and volume it uses but doesn't make", foreign[-600:])
    fail = case("fail-setup")[1]
    stop_at, rm_at = fail.find("koala stop w14-fail --wait"), fail.find("koala rm w14-fail")
    try:
        fail_state = json.loads(read("cases", "fail-inspect.out")).get("observedState")
    except ValueError:
        fail_state = None
    check(case("fail-setup")[0] == "1" and "setup-output-w14" in fail and "the setup command exited 3" in fail
          and "Done so far: VM w14-fail, VM w14-fail started." in fail and "To finish by hand:" in fail
          and "koala exec w14-fail -- sh -c 'echo setup-output-w14; exit 3'" in fail
          and "koala exec w14-fail -- echo never" in fail and 0 <= stop_at < rm_at
          and "is running" not in read("cases", "fail-setup.out") and fail_state == "Running",
          "W14 a failing setup stops, shows its output, says how to finish and how to remove, and leaves the VM running",
          fail[-700:] + f" state={fail_state}")
    check(ok("fail-stop") and ok("fail-rm"), "W14 the failed template's VM stops and is removed")
    again = case("template-recreate")[1]
    check(ok("rm-for-recreate") and ok("template-recreate") and f"credential {account}: the stored key" in again
          and "policy hermes-openai: the stored one, which is the same" in again
          and "volume hermes-data: the existing one, with its data" in again
          and '"status": "ok"' in read("cases", "health-recreate.out") and ok("stop-recreated"),
          "W14 after `koala rm hermes`, the same command reuses the stored key, the policy and the volume",
          again[-600:])

# --- W12: the readable views, from the real manager.
hostport = str((spec.get("network", {}).get("publish") or [{}])[0].get("hostPort", ""))
running = read("cases", "inspect-human-running.out")
check(ok("inspect-human-running") and all(text in running for text in (
          "  state      Running\n", "  mode       service, lean profile", "  resources  2 vCPUs, 2 GiB memory, 6 GiB disk",
          "  command    the image's entrypoint, with: gateway run", "  env        API_SERVER_ENABLED=true",
          "  internet   off", "  grants     broker openai -> policy hermes-openai (openai.broker.koala.internal)",
          f"  published  127.0.0.1:{hostport} -> 8642/tcp (loopback)", "  volumes    hermes-data at /opt/data, read-write",
          "  shares     none", "  secrets    none")) and "not listening" not in running,
      "W12 `inspect` of the running VM shows every section, with its live listener", running[:900])
failed_view = read("cases", "inspect-human-failed.out")
check(ok("inspect-human-failed") and re.search(r"^  state      Failed: GRANT_REQUIRED( \(broker grant hermes-openai refused: [a-z_]+\))? at ", failed_view, re.M) is not None and ", not listening" in failed_view,
      "W12 `inspect` of the Failed VM names the failure and its time", failed_view[:400])
stats_view = read("cases", "stats-human.out")
check(ok("stats-human") and "  state      Running, run " in stats_view and "2 GiB for the guest, plus " in stats_view
      and "reserved by the manager" in stats_view, "W12 `stats` reads as reservations with units", stats_view)
execution_view = read("cases", "execution-inspect-human.out")
check(ok("execution-inspect-human") and "  state      exited with code 0" in execution_view
      and "  logs       complete" in execution_view, "W12 `execution inspect` reads as a sentence", execution_view)
check("  stored     yes, in your login keychain for the broker; never shown" in read("cases", "credential-inspect-human.out"),
      "W12 `credential inspect` says where the key is", read("cases", "credential-inspect-human.out"))
check(ok("system-info") and "  manager    running, build " in read("cases", "system-info.out"),
      "W12 `system info` uses the layout", read("cases", "system-info.out"))

# --- AC5: the page's other paths and commands.
check(ok("policy-status") and ok("logs"), "the page's `koala policy status` and `koala logs hermes` work")
logs = case("logs")[1]
check("not PID 1" in logs and "Hermes Gateway Starting" in logs,
      "the gateway's output shows the not-PID-1 warning the page describes, and the gateway starting")
check(ok("edit-online") and ok("start-online") and '"status": "ok"' in read("cases", "health-online.out")
      and read("guest", "internet-on.out").strip() == "http=200",
      "AC5 keys in the VM: the page's stop, update (internet on) and start work, and the VM reaches the internet",
      read("guest", "internet-on.out") + case("edit-online")[1][-200:])
check(ok("edit-back") and case("start-disabled")[0] != "0" and "GRANT_REQUIRED" in case("start-disabled")[1],
      "AC5 troubleshooting: a disabled policy fails the start with GRANT_REQUIRED", case("start-disabled")[1][-200:])
for name in ("policy-enable", "credential-rm", "rm", "volume-rm", "policy-rm"):
    check(ok(name), f"teardown: {name} succeeds", case(name)[1][-200:])
check(read("keychain-during.txt").strip() == "present" and read("keychain-after-rm.txt").strip() == "absent"
      and read("keychain-after.txt").strip() == "absent", "the login-keychain canary existed, and is gone")
waited = int(read("exit-wait-halfseconds.txt").strip() or 99) / 2
check(read("workers-final.txt").strip() == "" and read("broker", "pids-final.txt").strip() == "",
      f"no worker or broker remains ({waited:.1f} s after the manager stopped)")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])
conflicts = [f"{d}/{n}" for d in ("cases", "guest") for n in sorted(os.listdir(os.path.join(E, d)))
             if n.endswith((".out", ".err")) and "409 CONFLICT" in read(d, n)]
check(not conflicts, "no 409 CONFLICT anywhere", str(conflicts))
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
