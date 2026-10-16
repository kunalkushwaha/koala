#!/usr/bin/env python3
"""W15 validator (see test-w15.sh).

  validate_w15.py EVIDENCE

Checks the acceptance criteria from the evidence alone: the archive's
trust, each case's exit, output and the cache it left, the http requests,
the keychain's cleanup and the user's own cache."""
import hashlib
import json
import re
import sys
from pathlib import Path

E = Path(sys.argv[1])
CASES = E / "cases"
checks, failures = 0, []


def check(condition, message):
    global checks
    checks += 1
    if not condition:
        failures.append(message)


def case(name):
    read = lambda suffix: (CASES / f"{name}.{suffix}").read_text()
    return {"out": read("out"), "err": read("err"), "exit": int(read("exit")), "cache": read("cache"),
            "parent": read("parent").split()}


def row(text, name):
    """A listing row's version, `vN` or `vN (downloaded)` (W16's tables), or None."""
    for line in text.splitlines():
        match = re.match(rf"^{re.escape(name)}\s+(v\d+(?: \(downloaded\))?)(?:\s|$)", line)
        if match:
            return match.group(1)
    return None


def tree_hashes(listing):
    """path -> sha256, from a cache listing's shasum lines."""
    hashes = {}
    for line in listing.splitlines():
        parts = line.split("  ", 1)
        if len(parts) == 2 and len(parts[0]) == 64:
            hashes[parts[1]] = parts[0]
    return hashes


# The archive trusts the throwaway key only.
install, trust = json.loads((E / "install.json").read_text()), json.loads((E / "trust.json").read_text())
check(install["trust"] == trust and list(trust) == ["w15-test"], "the archive's install.json trusts only w15-test")
other = json.loads((E / "other-key.json").read_text())
check(list(other) == ["w15-other"] and other["w15-other"] != trust["w15-test"], "the other key is another key")

# Before an update, and the refusals that come first: nothing is cached.
before = case("before-list")
check(before["exit"] == 0 and row(before["out"], "hermes") == "v1" and "(downloaded)" not in before["out"],
      "before-list: the built-in hermes v1")
for name, reason in [
    ("dev-build", "this one is a development build"),
    ("http-remote", "an http:// source must be on this Mac"),
    ("bad-scheme", "--source takes https://"),
    ("other-key-first", "The index is not signed by a key this koala trusts."),
]:
    result = case(name)
    check(result["exit"] == 1 and reason in result["err"], f"{name}: refused ({reason!r}): {result['err']!r}")
    check(result["cache"].strip() == "absent", f"{name}: nothing cached")

# A signed tree is cached, privately, with each file as published.
good = case("good")
check(good["exit"] == 0, f"good: exit 0: {good['err']!r}")
for line in ["serial 5, signed by w15-test", "  vm hermes v2: replaces built-in v1",
             "  policy openai v2: replaces built-in v1", "  policy anthropic v1: same as built-in",
             "  skipped vm future v1: this koala can't read it"]:
    check(line in good["out"], f"good: prints {line!r}")
modes = [line for line in good["cache"].splitlines() if line[:1] in "d-"]
check(modes and all(line.startswith("drwx------ ") if line[0] == "d" else line.startswith("-rw------- ")
                    for line in modes), "good: the cache is 0700 directories and 0600 files")
published = {"./" + str(path.relative_to(E / "good-tree")): hashlib.sha256(path.read_bytes()).hexdigest()
             for path in (E / "good-tree").rglob("*") if path.is_file()}
check(tree_hashes(good["cache"]) == published and len(published) == 10,
      "good: the cache holds exactly the published tree, byte for byte (index, signature, 8 templates)")
check(good["parent"] == [".", "..", "templates"], f"good: no staging directory is left: {good['parent']}")

again = case("good-again-json")
reply = json.loads(again["out"]) if again["exit"] == 0 else {}
check(reply.get("serial") == 5 and reply.get("keyId") == "w15-test", "good-again-json: the same serial is accepted")
check({"kind": "vm", "name": "hermes", "version": 2, "builtInVersion": 1, "used": True} in reply.get("templates", []),
      "good-again-json: hermes v2 is used")
check({"kind": "policy", "name": "anthropic", "version": 1, "builtInVersion": 1, "used": False} in reply.get("templates", []),
      "good-again-json: anthropic v1 is not used")
check([item["name"] for item in reply.get("skipped", [])] == ["future"], "good-again-json: future is skipped")
check(tree_hashes(again["cache"]) == published, "good-again-json: the same tree")

# The newer templates are used.
listed = case("list")
check(listed["exit"] == 0 and row(listed["out"], "hermes") == "v2 (downloaded)" and "(W15 test v2)" in listed["out"]
      and row(listed["out"], "openai") == "v2 (downloaded)" and row(listed["out"], "slack") == "v1",
      "list: hermes v2, downloaded")
check("future" not in listed["out"], "list: the skipped template is not listed")
items = json.loads(case("list-json")["out"])["templates"]
check([(item["name"], item["version"], item["source"]) for item in items] == [("hermes", 2, "downloaded")],
      "list-json: hermes v2, downloaded")
inspected = case("inspect")
check(inspected["exit"] == 0 and inspected["out"].startswith("hermes v2 (downloaded):"), "inspect: hermes v2 (downloaded)")
policies = case("policy-templates")["out"]
check(row(policies, "openai") == "v2 (downloaded)", "policy-templates: openai v2, downloaded")
check(row(policies, "anthropic") == "v1", "policy-templates: anthropic built in")
entries = {item["name"]: item for item in json.loads(case("policy-templates-json")["out"])["templates"]}
check(entries["openai"]["version"] == 2 and entries["openai"]["source"] == "downloaded"
      and entries["slack"]["source"] == "built-in", "policy-templates-json: openai v2 downloaded, slack built in")
printed = case("policy-print")
document = json.loads(printed["out"]) if printed["exit"] == 0 else {}
template = document.get("template") or {}
check((template.get("name"), template.get("version")) == ("openai", 2), f"policy-print: rendered from openai v2: {template}")

# Refused, and the cache left exactly as it was.
for name, reason in [
    ("other-key", "The index is not signed by a key this koala trusts."),
    ("older", "The index (serial 4) is older than the one already downloaded (serial 5)."),
    ("changed-file", "templates/vm/hermes.json does not match the index's sha256."),
    ("changed-index", "The index changed after it was signed."),
    ("missing-file", "templates/policy/slack.json: missing"),
    ("oversized", "templates/index.json: larger than 262144 bytes"),
    ("wrong-version", "templates/vm/hermes.json is hermes v2, not v3 as the index says."),
    ("redirect", "templates/index.json: HTTP 302 (redirects are not followed)"),
]:
    result = case(name)
    check(result["exit"] == 1 and "template update refused; nothing changed" in result["err"] and reason in result["err"],
          f"{name}: refused ({reason!r}): {result['err']!r}")
    check(result["cache"] == again["cache"], f"{name}: the cache is unchanged")
    check(result["parent"] == [".", "..", "templates"], f"{name}: no staging directory is left")
requests = (E / "redirect-requests.log").read_text().splitlines()
check(len(requests) == 1 and requests[0].startswith("/templates/index.json "), f"redirect: one request, not followed: {requests}")

# Over loopback http: every file once, with no cookie or credential.
http = case("http")
check(http["exit"] == 0 and "serial 6, signed by w15-test" in http["out"], f"http: kept serial 6: {http['err']!r}")
requests = (E / "http-requests.log").read_text().splitlines()
paths = sorted(line.split(" ")[0] for line in requests)
check(paths == sorted("/templates" + path[1:] for path in published), f"http: each published file once: {paths}")
check(all(line.endswith("cookie=None authorization=None") for line in requests), "http: no cookie or authorization sent")

# Ctrl-C while the server doesn't answer: exit 130 at once, nothing kept.
interrupted = case("interrupt")
seconds = int((CASES / "interrupt.seconds").read_text())
check(interrupted["exit"] == 130 and "template update interrupted; nothing changed" in interrupted["err"],
      f"interrupt: exit 130: {interrupted['exit']} {interrupted['err']!r}")
check(seconds <= 8, f"interrupt: stopped within seconds of Ctrl-C, not at the 30 s timeout ({seconds} s)")
check(interrupted["cache"] == http["cache"] and interrupted["parent"] == [".", "..", "templates"],
      "interrupt: the cache is unchanged, and no staging directory is left")
requests = (E / "stall-requests.log").read_text().splitlines()
check(len(requests) == 1 and requests[0].startswith("/templates/index.json "), f"interrupt: one request: {requests}")

# A cache changed on disk is ignored with a warning; an update repairs it.
tampered = case("tampered-list")
check(tampered["exit"] == 0 and "koala: ignoring the downloaded templates (templates/vm/hermes.json does not match "
      "the index's sha256); koala template update downloads them again" in tampered["err"],
      f"tampered-list: warns: {tampered['err']!r}")
check(row(tampered["out"], "hermes") == "v1" and "(downloaded)" not in tampered["out"], "tampered-list: the built-in hermes")
check(row(case("tampered-policy-templates")["out"], "openai") == "v1", "tampered-policy-templates: the whole cache is ignored")
check(case("repair")["exit"] == 0 and row(case("repaired-list")["out"], "hermes") == "v2 (downloaded)",
      "repair: the same serial repairs the cache")

# The user's own cache, and the keychain.
check((E / "user-cache-before.txt").read_text() == (E / "user-cache-after.txt").read_text(),
      "the user's own template cache is untouched")
cleanup = (E / "keychain-cleanup.txt").read_text()
check("keychain file: absent" in cleanup and "in the search list: 0" in cleanup, f"the test keychain is gone: {cleanup!r}")

if failures:
    print("\n".join("FAIL: " + failure for failure in failures))
    print(f"W15 validation failed: {len(failures)} of {checks} checks")
    sys.exit(1)
print(f"W15 validation passed: {checks} checks")
