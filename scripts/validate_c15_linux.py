#!/usr/bin/env python3
"""C15: validates test-c15-linux.sh's evidence (#249): disks made before still
work after the upgrade; new disks and volumes are journaled; a command whose
result can't be written ends lost, the VM stopped; and hard stops during
heavy writes leave disks the guest repairs. C15A (#261): a VM whose disk is
full boots, and its resolver file is written only when it differs. One
PASS/FAIL line per check, then a RESULT line."""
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


def features(dump):
    found = re.search(r"Filesystem features:\s*(.*)", dump)
    return found.group(1).split() if found else []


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


check(read("install-old.exit").strip() == "0", "preview.16 installs", read("install-old.log")[-300:])
check(read("install-new.exit").strip() == "0", "this build installs over it (an upgrade)", read("install-new.log")[-300:])

# 1. Made by preview.16: no journal.
check(all(ok(n) for n in ("oldvol-create", "old-create", "old-start", "old-mark", "old-stop")),
      "preview.16 makes a VM with a volume, and marks both", why("old-create", "old-start", "old-mark"))
for name in ("old", "oldvol"):
    dump = read("disks", f"{name}-before.dumpe2fs")
    check(dump and "has_journal" not in features(dump), f"preview.16's {name} disk has no journal", dump[:300])
old_fill, old_full = fields(read("full", "oldfull-fill.txt")), fields(read("full", "oldfull-exec.txt"))
check(ok("oldfull-create") and ok("oldfull-start") and old_fill.get("exit") == "124" and old_full.get("exit") == "124",
      "for comparison: preview.16's worker never ends a command whose result can't be written "
      "(the fill, 120 s, and the next command, 90 s)",
      f"{old_fill} {old_full} " + read("full", "oldfull-fill.out")[-200:] + read("full", "oldfull-exec.out")[-200:])

# 2. A disk made before, with this build.
check(ok("old-start-new") and ok("old-read") and ok("old-stop-new"),
      "after the upgrade, the VM made by preview.16 starts, runs a command and stops",
      why("old-start-new", "old-read"))
text = read("cli", "old-read.out")
check("made-by-preview16" in text and "vol-by-preview16" in text and "after-upgrade" in text,
      "its disk and its volume keep what preview.16 wrote, and take new writes", text[-200:])
check("has_journal" not in features(read("disks", "old-after.dumpe2fs")), "its disk is left as it was (no journal)")
old_text, old_stat, _ = resolver("old-resolv-old")
new_text, new_stat, _ = resolver("old-resolv-new")
check(ok("old-resolv-old") and ok("old-resolv-new") and old_text == RESOLVER and new_text == RESOLVER
      and new_stat.get("inode") and new_stat.get("inode") == old_stat.get("inode")
      and new_stat.get("mtime") == old_stat.get("mtime"),
      "C15A: its first boot after the upgrade leaves the resolver file preview.16 wrote untouched "
      "(the same text, inode and time)", f"{old_text!r} {old_stat} | {new_text!r} {new_stat}")

# 3. New disks and volumes.
check(all(ok(n) for n in ("newvol-create", "fresh-create", "fresh2-create", "fresh-start", "fresh-stop",
                          "fresh2-start", "fresh2-stop")),
      "this build makes a volume and two VMs, which start and stop", why("fresh-create", "fresh-start", "fresh2-start"))
text1, stat1, rest1 = resolver("fresh-resolv1")
check(ok("fresh-resolv1") and text1 == RESOLVER and stat1.get("kind") == "file",
      "C15A: a new VM boots with the resolver file", f"{text1!r} {stat1}")
check(answered(rest1), "C15A: DNS answers through it (192.168.127.1)", rest1[-300:])
text2, stat2, _ = resolver("fresh-resolv2")
check(stat1.get("hostname") and stat1.get("hostname") == stat1.get("hostfile")
      and stat2.get("hostname") and stat2.get("hostname") == stat2.get("hostfile")
      and stat1.get("hostname") != stat2.get("hostname"),
      "C15A: the hostname is set at boot, matches /etc/hostname, and is new each boot (as before)",
      f"{stat1} {stat2}")
check(ok("fresh-edit") and ok("fresh-start-b") and text2 == RESOLVER and stat2.get("inode") == stat1.get("inode"),
      "C15A: a resolver file edited in the guest is rewritten in place at the next boot (the same inode)",
      f"{text2!r} {stat1} {stat2} " + why("fresh-edit", "fresh-start-b"))
text3, stat3, rest3 = resolver("fresh-resolv3")
check(ok("fresh-link") and ok("fresh-start-c") and text3 == RESOLVER and stat3.get("kind") == "file"
      and answered(rest3),
      "C15A: a resolver symlink is replaced by the file at the next boot, and DNS answers",
      f"{text3!r} {stat3} " + why("fresh-link", "fresh-start-c"))
uuids = []
for name, capacity in (("fresh", 1 << 30), ("fresh2", 2 << 30), ("newvol", 1 << 30)):
    dump = read("disks", f"{name}.dumpe2fs")
    stat = fields(read("disks", f"{name}.stat"))
    created = fields(read("disks", f"{name}-created.stat"))
    check("has_journal" in features(dump) and re.search(r"Filesystem state:\s*clean", dump) is not None,
          f"{name}: journaled and clean", dump[:400])
    check(stat.get("size") == str(capacity) and created.get("size") == str(capacity),
          f"{name}: exactly the capacity asked for ({capacity // MIB} MiB)", f"{created} {stat}")
    allocated = int(created.get("blocks") or 10 ** 12) * 512
    check(allocated < journal_bytes(capacity),
          f"{name}: as created, it allocates less than its journal ({allocated // 1024} KiB of a "
          f"{journal_bytes(capacity) // MIB} MiB journal): the journal's zeros are holes", str(created))
    check(stat.get("fs_uuid") and stat.get("fs_uuid") == stat.get("journal_uuid"),
          f"{name}: the journal's superblock carries the disk's own UUID", str(stat))
    check(stat.get("clean") == "0" and stat.get("fixes") == "0", f"{name}: e2fsck finds it clean", str(stat))
    uuids.append(stat.get("fs_uuid"))
check(len(set(uuids)) == 3 and all(uuids), "the three disks' UUIDs are all different", str(uuids))
check("ext4-journal-v2" in read("disks", "templates.txt"), "the blank templates are the journaled format",
      read("disks", "templates.txt")[-300:])

# 4. A full disk. The fill's own result can't be written: the worker stops
# the VM, the manager records it Failed and the fill lost.
fill = fields(read("full", "full-fill.txt"))
fill_text = read("full", "full-fill.out")
check(ok("full-create") and ok("full-start") and "small_files=" in fill_text
      and re.search(r"\s0\s+100%", fill_text) is not None,
      "a full 256 MiB disk: the fill leaves no space", fill_text[-300:])
check(fill.get("exit") not in (None, "124") and int(fill.get("seconds") or 999) < 100,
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

# 5. Hard stops during heavy writes. A disk is clean when e2fsck, after
# replaying its journal, changes nothing but the free summary counts (which
# the kernel recomputes after a crash) and then finds no problem.
def clean(r, prefix):
    return r.get(prefix + "clean") == "0" and r.get(prefix + "fixes") == "0"


replays = 0
for i in range(1, 21):
    r = fields(read("stress", f"fresh-{i}.txt"))
    replays += int(r.get("kill_root_replayed") == "1") + int(r.get("kill_vol_replayed") == "1")
    killed = r.get("start") == "0" and r.get("pid") and r.get("after_kill") not in (None, "", "running")
    check(killed and clean(r, "kill_root_") and clean(r, "kill_vol_"),
          f"journaled, round {i} ({r.get('target', '?')} killed): both disks as the guest will find them "
          f"are clean once their journal is replayed", str(r))
    check(r.get("restart") == "0" and r.get("probe") == "0" and r.get("ext4_errors") == "0"
          and r.get("stop") == "0" and clean(r, "root_") and clean(r, "vol_"),
          f"journaled, round {i}: it starts again, writes to both disks with no ext4 error, stops, "
          f"and both disks are clean", str(r) + " " + read("stress", f"fresh-{i}-probe.out")[-150:])
check(replays > 0, f"the kills left work for the journals ({replays} of 40 disk copies replayed one)")
damaged = []
for i in range(1, 11):
    r = fields(read("stress", f"old-{i}.txt"))
    if any(r.get(k, "0") != "0" for k in ("kill_root_raw_exit", "kill_vol_raw_exit", "root_raw_exit", "vol_raw_exit",
                                           "probe", "ext4_errors")):
        damaged.append(i)
# Not a check: an unjournaled disk is damaged only by some kills (the first
# run: 4 of 10; the second: none).
print(f"NOTE for comparison, without a journal: {len(damaged)} of 10 rounds left a damaged disk (rounds {damaged})")

print("NOTE for comparison: preview.16 " + ("starts" if ok("oldfull-restart") else "does not start")
      + " a VM whose disk is full: " + read("cli", "oldfull-restart.out").strip().replace("\n", " ")[-160:])
check(not read("strays-after.txt").strip(), "no worker or hypervisor left running", read("strays-after.txt"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
