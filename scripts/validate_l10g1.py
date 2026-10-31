#!/usr/bin/env python3
"""L10G1: validates test-l10g1.sh's evidence. One PASS/FAIL line per check,
then a RESULT line. EXPECT is `fixed` (the shares into the install root are
refused) or `gap` (the code before the fix: versions/ is accepted)."""
import os
import sys

E, EXPECT = sys.argv[1], sys.argv[2]
passed = failed = 0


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


def created(name):
    return read("cli", f"create-{name}.exit").strip() == "0"


def refused(name):
    """Refused with GRANT_REQUIRED: the CLI's line and the operation's record.
    Neither carries the reason; the gap run (the same shares accepted before
    the fix) ties it to the private roots."""
    return (not created(name) and "GRANT_REQUIRED" in read("cli", f"create-{name}.out")
            and '"errorCode":"GRANT_REQUIRED"' in read("cli", f"create-{name}.operation.json"))


def detail(name):
    return (read("cli", f"create-{name}.out") + read("cli", f"create-{name}.operation.json")).strip()[-300:]


check(read("manager.log") != "" and read("cli", "create-unrelated.exit") != "", "the manager ran and answered")
check(created("unrelated"), "a share of an unrelated directory is accepted", detail("unrelated"))
check(created("beside"), "a share beside manager.json, not one of the root's entries, is accepted", detail("beside"))
for name, what in (("root", "the install root"), ("parent", "the install root's parent")):
    check(refused(name), f"a share of {what} is refused (GRANT_REQUIRED)", detail(name))
if EXPECT == "fixed":
    for name, what in (("versions", "versions/"), ("downloads", "downloads/"), ("logs", "logs/")):
        check(refused(name), f"a share of {what} is refused (GRANT_REQUIRED)", detail(name))
    check(read("versions-manager-before.txt") == read("versions-manager-after.txt"),
          "the manager binary in versions/ is unchanged")
else:
    check(created("versions"), "the gap: a writable share of versions/ is accepted", detail("versions"))
    check(created("downloads") and created("logs"), "the gap: writable shares of downloads/ and logs/ are accepted",
          detail("logs"))
    check(read("cli", "guest-write.exit").strip() == "0" and read("versions-planted.txt").strip() == "planted",
          "the gap: the guest wrote a file into versions/", read("cli", "guest-write.err")[-300:])
    check(read("versions-manager-before.txt") != read("versions-manager-after.txt"),
          "the gap: the guest replaced the manager binary in versions/")
check(not read("strays-after.txt").strip(), "no worker left running", read("strays-after.txt"))
print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed}/{passed + failed})")
sys.exit(1 if failed else 0)
