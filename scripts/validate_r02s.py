#!/usr/bin/env python3
"""R02S validator (see test-r02s.sh).

  validate_r02s.py EVIDENCE"""
import json
import os
import sys

E = sys.argv[1]
checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def ok(name):
    return read("cases", f"{name}.exit").strip() == "0"


def load(name):
    try:
        return json.loads(read("cases", f"{name}.out"))
    except ValueError:
        return None


expected = read("expected-version.txt").strip()
check(ok("version") and read("cases", "version.out").strip() == f"koala {expected}",
      f"the archive's koala is {expected}", read("cases", "version.out").strip())

NAMES = ["anthropic", "discord", "github", "openai", "slack", "telegram"]

# The table.
table = read("cases", "policy-templates.out").splitlines()
check(ok("policy-templates") and table[:1] == ["NAME       VERSION  SERVICE            KEY            DEFAULT GROUPS"],
      "policy templates: the table's header", table[:1])
rows = {line.split()[0]: line for line in table[1:] if line and not line.startswith("Details")}
check(sorted(rows) == NAMES, "policy templates: one row per built-in template", sorted(rows))
check(rows.get("openai", "").split() == ["openai", "v1", "api.openai.com", "bearer", "token", "chat,", "models"],
      "policy templates: openai's row", rows.get("openai"))
check(rows.get("telegram", "").split()[3:5] == ["URL", "path"] and rows.get("github", "").split()[3:5] == ["GitHub", "App"],
      "policy templates: the KEY column in words", [rows.get("telegram"), rows.get("github")])
check(table[-1:] == ["Details: koala policy templates NAME"], "policy templates: points at the details", table[-1:])
check(all(len(line) <= 100 for line in table), "policy templates: every line within 100 columns")

# The details.
openai = read("cases", "policy-templates-openai.out").splitlines()
check(ok("policy-templates-openai") and openai[:1] == ["openai v1 (built in)"]
      and "  key        a bearer token" in openai and "  --model    pins the \"model\" field" in openai
      and "  use        koala policy create NAME --template openai --model M" in openai
      and any(line.startswith("  about      OpenAI, and APIs with the same shape") for line in openai),
      "policy templates openai: the details and the command to use it", openai)
github = read("cases", "policy-templates-github.out").splitlines()
check(ok("policy-templates-github") and "  key        a GitHub App key, sent as 1-hour tokens it mints" in github
      and github[-1:] == ["  use        koala policy create NAME --template github --app-id ID --installation-id ID --repo OWNER/NAME"],
      "policy templates github: the GitHub App's key and flags", github)
check(read("cases", "policy-templates-unknown.exit").strip() == "1"
      and read("cases", "policy-templates-unknown.err").strip() == "koala: no template nope; see koala policy templates",
      "policy templates nope: refused, naming the list", read("cases", "policy-templates-unknown.err"))

# template list: both kinds, grouped.
listing = read("cases", "template-list.out").splitlines()
check(ok("template-list") and listing[:2] == ["VM templates (koala create NAME --template T)", "NAME    VERSION  DESCRIPTION"]
      and listing[2].startswith("hermes  v1       The Hermes agent's gateway"),
      "template list: the VM templates first", listing[:3])
policy_at = listing.index("Policy templates (koala policy create NAME --template T)") if \
    "Policy templates (koala policy create NAME --template T)" in listing else -1
check(policy_at > 0 and [line.split()[0] for line in listing[policy_at + 2:policy_at + 8]] == NAMES,
      "template list: then the policy templates", listing[policy_at:policy_at + 8])
check(listing[-1:] == ["Details: koala template inspect T, koala policy templates NAME"],
      "template list: points at the details", listing[-1:])

# JSON.
full = load("policy-templates-json") or {}
check(sorted(t.get("name") for t in full.get("templates", [])) == NAMES
      and all({"name", "version", "description", "source", "scheme", "origin", "groups", "defaultGroups", "modelField"}
              <= set(t) for t in full.get("templates", [])),
      "policy templates --json: unchanged fields", str(full)[:200])
one = load("policy-templates-openai-json") or {}
check(one.get("name") == "openai" and one.get("version") == 1 and one.get("origin") == "https://api.openai.com",
      "policy templates openai --json: one object", str(one)[:200])
both = load("template-list-json") or {}
check([t.get("name") for t in both.get("templates", [])] == ["hermes"]
      and sorted(t.get("name") for t in both.get("policyTemplates", [])) == NAMES,
      "template list --json: templates (VM) and policyTemplates", str(both)[:200])
check(ok("help-policy-templates") and "policy templates [NAME]" in read("cases", "help-policy-templates.out"),
      "help policy templates names [NAME]", read("cases", "help-policy-templates.out")[:200])

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
