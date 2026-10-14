#!/usr/bin/env python3
"""B01C1 guest requests, run inside the VM. Test-only.

  python3 b01c1_guest.py TAG PHASE

The GitHub REST API through the broker grant at $GITHUB_API_URL, with only
Python's standard library and a placeholder token (the broker replaces it).
PHASE 1: the journey, and requests outside the policy. PHASE 8: one read
through the second grant. PHASE 2 (after the first token is near expiry) and
3 (after the stand-in revoked every token): one read each, and phase 3 a
second read. Prints one JSON object."""
import base64
import json
import os
import sys
import urllib.error
import urllib.request

TAG, PHASE = sys.argv[1], sys.argv[2]
# Phase 8: the second grant (a key stored from PKCS#8), named here because
# both grants' environments set GITHUB_API_URL and the later one wins.
API = "http://gh8.broker.koala.internal" if PHASE == "8" else os.environ.get("GITHUB_API_URL", "")
HEADERS = {"Authorization": "Bearer koala-brokered", "Accept": "application/vnd.github+json",
           "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "koala-b01c1-guest"}
out = {"phase": PHASE, "env": {k: v for k, v in sorted(os.environ.items()) if k.startswith(("GITHUB", "GH_"))}}


def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    headers = dict(HEADERS, **({"Content-Type": "application/json"} if data else {}))
    request = urllib.request.Request(API + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return {"status": response.status, "body": response.read(8192).decode("utf-8", "replace")}
    except urllib.error.HTTPError as error:
        return {"status": error.code, "body": error.read(8192).decode("utf-8", "replace")}
    except Exception as error:  # noqa: BLE001 - recorded, not raised
        return {"status": None, "error": f"{type(error).__name__}: {str(error)[:200]}"}


if PHASE == "1":
    out["repo"] = call("GET", "/repos/acme/app")
    out["file"] = call("GET", "/repos/acme/app/contents/docs/guide/intro.md?ref=main")
    try:
        out["fileText"] = base64.b64decode(json.loads(out["file"]["body"])["content"]).decode()
    except (ValueError, KeyError, TypeError):
        out["fileText"] = None
    out["issues"] = call("GET", "/repos/acme/app/issues?state=open&per_page=5")
    out["comment"] = call("POST", "/repos/acme/app/issues/7/comments", {"body": f"hello from the VM {TAG}"})
    out["otherRepo"] = call("GET", "/repos/acme/other")
    out["otherOwner"] = call("GET", "/repos/evil/app")
    out["deleteRepo"] = call("DELETE", "/repos/acme/app")
    out["mintFromVM"] = call("POST", "/app/installations/4242/access_tokens", {})
    out["revokeFromVM"] = call("DELETE", "/installation/token")
    out["dotSegments"] = call("GET", "/repos/acme/app/contents/docs/../../other")
    out["notInRules"] = call("PUT", "/repos/acme/app/pulls/1/merge", {})
    out["reflect"] = call("GET", "/repos/acme/app/contents/reflect.txt")
else:
    out["read"] = call("GET", "/repos/acme/app")
    if PHASE == "3":
        out["readAgain"] = call("GET", "/repos/acme/app")
print(json.dumps(out, indent=1))
