#!/usr/bin/env python3
"""C15 (#262) and C15A (#268) on macOS: validates test-c15-mac.sh's evidence.
A disk made by preview.16 still works after the upgrade; the blank templates
are journaled, their journal's zeros not allocated; a command whose result
can't be written ends lost, the VM stopped; a VM whose disk is full boots,
and its resolver file is written only when it differs. One PASS/FAIL line
per check, INFO lines for comparisons, then a RESULT line."""
import json
import os
import re
import sys

E = sys.argv[1]
passed = failed = 0
MIB = 1 << 20


def check(cond, label, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS {label}")
    else:
        failed += 1
        print(f"FAIL {label}" + (f": {detail}" if detail else ""))


def read(*parts):
    path = os.path.join(E, *parts)
    return open(path, encoding="utf-8", errors="replace").read() if os.path.exists(path) else ""


def ok(name):
    return read("cli", name + ".exit").strip() == "0"


def why(*names):
    return " | ".join((read("cli", n + ".err") or read("cli", n + ".out"))[-200:] for n in names)


def fields(text):
    """key=value pairs, as the harness writes them."""
    return dict(re.findall(r"(\w+)=(\S*)", text))


def journal_bytes(capacity):
    maximum = 1 << 30 if capacity > 128 << 30 else 128 * MIB
    return min(max(capacity // 64 // 4096 * 4096, 1024 * 4096), maximum)


RESOLVER = "nameserver 192.168.127.1\noptions timeout:1 attempts:2\n"


def resolver(name):
    """The resolver file's text, its inode and time, its kind, and nslookup."""
    text, _, rest = read("cli", name + ".out").partition("---\n")
    return text, fields(rest), rest


def answered(rest):
    """nslookup used 192.168.127.1, and it answered (an answer or a refusal)."""
    return re.search(r"Server:\s*192\.168\.127\.1", rest) is not None and "timed out" not in rest \
        and "no servers could be reached" not in rest


def result(name):
    try:
        body = json.loads(read("full", name + "-result.json") or "{}")
    except json.JSONDecodeError:
        return {}
    return body.get("execution", body) if isinstance(body, dict) else {}

# 1. preview.16, and its worker with a full disk (for comparison).
check(all(ok(n) for n in ("oldvol-create", "old-create", "old-start", "old-mark", "old-stop")),
      "preview.16 makes a lean VM with a volume and marks it", why("old-create", "old-start", "old-mark"))
old_fill = fields(read("full", "oldfull-fill.txt"))
print(f"INFO preview.16 with a full disk: the fill ended with exit {old_fill.get('exit')} after "
      f"{old_fill.get('seconds')} s (142: stopped at its time limit); started again: "
      f"{'booted' if ok('oldfull-restart') else 'failed: ' + why('oldfull-restart').strip()[-120:]}")

# 2. This build over it.
check(ok("old-start-new") and ok("old-read") and ok("old-stop-new"),
      "after the upgrade, preview.16's VM starts and runs a command", why("old-start-new", "old-read"))
text = read("cli", "old-read.out")
check("made-by-preview16" in text and "vol-by-preview16" in text and "after-upgrade" in text,
      "its disk and volume keep what preview.16 wrote, and take new writes", text[-300:])
new_text, _, _ = resolver("old-resolv-new")
check(ok("old-resolv-new") and new_text == RESOLVER, "C15A: after the upgrade its resolver file is the expected text",
      new_text[-200:])

# 3. A new VM: the resolver file and hostname (C15A); the templates (C15).
text1, stat1, rest1 = resolver("fresh-resolv1")
check(ok("fresh-resolv1") and text1 == RESOLVER and stat1.get("kind") == "file",
      "C15A: a new VM's resolver file is the expected text, a file", text1 + str(stat1))
check(answered(rest1), "C15A: DNS answers through it (192.168.127.1)", rest1[-300:])
text2, stat2, _ = resolver("fresh-resolv2")
check(stat1.get("hostname") and stat1.get("hostname") == stat1.get("hostfile")
      and stat2.get("hostname") and stat2.get("hostname") == stat2.get("hostfile")
      and stat1.get("hostname") != stat2.get("hostname"),
      "C15A: the hostname is /etc/hostname's, and is new after a stop and start", f"{stat1} {stat2}")
check(ok("fresh-edit") and ok("fresh-start-b") and text2 == RESOLVER and stat2.get("inode") == stat1.get("inode"),
      "C15A: an edited resolver file is rewritten in place at the next boot", f"{text2!r} {stat1} {stat2}")
text3, stat3, _ = resolver("fresh-resolv3")
check(ok("fresh-link") and ok("fresh-start-c") and text3 == RESOLVER and stat3.get("kind") == "file",
      "C15A: a resolver symlink is replaced by the file", f"{text3!r} {stat3}")
templates = read("templates.txt")
check("ext4-journal-v2" in templates, "C15: the blank templates are the journaled format", templates[-300:])
sizes = {}
for line in templates.splitlines():  # ls -ls: blocks mode links owner group size month day time path
    parts = line.split()
    if len(parts) >= 10 and "ext4-journal-v2" in parts[-1]:
        sizes[parts[-1]] = int(parts[5])
used = {line.split()[1]: int(line.split()[0]) for line in read("templates-du.txt").splitlines() if line.strip()}
punched = [(os.path.basename(p), size, used.get(p)) for p, size in sizes.items()]
# Releasing the journal's zeros only saves space; APFS returns success and
# frees nothing for small journals, and C22 (#262) accepts that. Reported, not
# required.
check(punched and all(kib is not None for _, _, kib in punched), "C15: the templates' size on disk is measured",
      str(punched))
for name, size, kib in punched:
    freed = "released" if kib is not None and kib * 1024 < journal_bytes(size) else "not released (APFS, C22)"
    print(f"INFO {name}: size {size} bytes, {kib} KiB on disk, journal {journal_bytes(size) // MIB} MiB: {freed}")

# 4. A full disk. The fill's own result can't be written: the worker stops
# the VM, the manager records it Failed and the fill lost.
fill = fields(read("full", "full-fill.txt"))
fill_text = read("full", "full-fill.out")
check(ok("full-create") and ok("full-start") and "small_files=" in fill_text
      and re.search(r"\s0\s+100%", fill_text) is not None,
      "a full 256 MiB disk: the fill leaves no space", fill_text[-300:])
check(fill.get("exit") not in (None, "142") and int(fill.get("seconds") or 999) < 100,
      "a command whose result can't be written ends promptly (preview.16's never ends)",
      str(fill) + " " + fill_text[-200:])
execution = result("full-fill")
check(execution.get("state") == "failed" and execution.get("reason") == "lost"
      and execution.get("exitCode") is None and execution.get("signal") is None,
      "it ends failed, lost, with no exit code or signal made up", json.dumps(execution)[:300])
try:
    state = json.loads(read("cli", "full-state.out") or "{}")
except json.JSONDecodeError:
    state = {}
vm = state.get("vm", state) if isinstance(state, dict) else {}
code = (vm.get("lastFailure") or {}).get("code")
check(vm.get("observedState") == "Failed" and code in ("WORKER_STOPPED_UNEXPECTEDLY", "WORKER_LOST"),
      f"the worker stopped the VM: Failed, {code}", json.dumps(vm)[:300])
# C15A (#261): started again while still full, it boots (the resolver file
# is not rewritten); a command that frees space completes, the next one runs.
check(ok("full-restart"), "C15A: started again while its disk is still full, the VM boots",
      why("full-restart") + read("full", "full-restart-worker.stderr")[-300:])
freed = result("full-free")
check(fields(read("full", "full-free.txt")).get("exit") == "0" and freed.get("state") == "completed"
      and freed.get("exitCode") == 0,
      "C15A: a command that frees space completes, exit 0", read("full", "full-free.out")[-300:] + json.dumps(freed)[:200])
after = result("full-after")
check(fields(read("full", "full-after.txt")).get("exit") == "0" and after.get("state") == "completed"
      and after.get("exitCode") == 0,
      "C15A: and the next command runs", read("full", "full-after.out")[-200:] + json.dumps(after)[:200])

check(not read("strays-after.txt").strip(), "no worker left running", read("strays-after.txt"))
print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed}/{passed + failed})")
sys.exit(1 if failed else 0)
