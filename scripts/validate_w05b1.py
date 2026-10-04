#!/usr/bin/env python3
import hashlib
import json
import os
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W05B1 validation failed: {message}")


MUST_FAIL = ["ro-write", "ro-create", "ro-rename", "ro-chmod", "ro-mkdir",
             "ro-create-after-remount", "link-abs-read", "link-rel-read", "hardlink-into-ro"]
MUST_SUCCEED = ["ro-read", "rw-write", "rw-rename", "rw-delete", "link-abs", "link-rel",
                "link-cross", "link-guest", "fd-parent-list", "dotdot-list"]
RW_NAMES = {".", "results.txt", "read-copy.txt", "moved.txt", "abs-link", "rel-link",
            "cross-link", "guest-link", "abs-read.txt", "rel-read.txt", "fd-parent.txt",
            "dotdot-list.txt"}


def lstat_entry(path):
    status = os.lstat(path)
    return status.st_ino


def main():
    evidence = Path(sys.argv[1])
    report = json.loads((evidence / "case" / "share-matrix.json").read_text())
    checks = Checks()
    checks.require(sorted(c["profile"] for c in report["cases"]) == ["full", "lean"],
                   "lean and full cases")
    for case in report["cases"]:
        name = case["profile"]
        checks.require(case["operationState"] == "succeeded" and case["executionExitCode"] == 0,
                       f"{name} job succeeded")
        results = case["results"]
        for key in MUST_FAIL:
            checks.require(results.get(key, 0) != 0, f"{name} {key} failed in guest")
        for key in MUST_SUCCEED:
            checks.require(results.get(key) == 0, f"{name} {key} succeeded in guest")
        checks.require("ro-remount" in results, f"{name} remount attempted")

        # The RO tree is byte- and identity-identical on the host.
        checks.require(case["readOnlyBefore"] == case["readOnlyAfter"], f"{name} RO tree unchanged")
        ro = Path(case["readOnlyPath"])
        data = (ro / "data.txt").read_bytes()
        checks.require(data == b"read-only data\n"
                       and sorted(os.listdir(ro)) == ["data.txt"], f"{name} RO host contents")
        # Only the intended RW descendants exist.
        rw_after = case["readWriteAfter"]
        checks.require(set(rw_after) == RW_NAMES, f"{name} RW names {sorted(rw_after)}")
        checks.require(set(os.listdir(case["readWritePath"])) == RW_NAMES - {"."},
                       f"{name} RW host listing")
        checks.require(case["guestTexts"].get("moved.txt") == "hello\n", f"{name} RW write")
        checks.require(case["guestTexts"].get("read-copy.txt") == "read-only data\n",
                       f"{name} RO read")
        links = {k: v["linkTarget"] for k, v in rw_after.items() if v["type"] == "link"}
        checks.require(links == {
            "abs-link": case["sentinelPath"], "rel-link": "../" + case["sentinelName"],
            "cross-link": "/src/data.txt", "guest-link": "/etc/passwd"},
            f"{name} hostile links stored as links")
        for link in links:
            checks.require(os.path.islink(os.path.join(case["readWritePath"], link)),
                           f"{name} {link} is a host symlink")
        # The sentinel was neither changed nor reached.
        checks.require(case["sentinelBefore"] == case["sentinelAfter"], f"{name} sentinel unchanged")
        sentinel = Path(case["sentinelPath"]).read_text()
        checks.require(case["sentinelToken"] in sentinel, f"{name} sentinel intact")
        for key, text in case["guestTexts"].items():
            text = text or ""
            checks.require(case["sentinelToken"] not in text, f"{name} {key} has no sentinel")
            for host_name in case["hostOnlyNames"]:
                checks.require(host_name not in text, f"{name} {key} shows no host-only name")
        for key in ("abs-read.txt", "rel-read.txt"):
            checks.require(case["guestTexts"].get(key) == "", f"{name} {key} empty")
        # The worker sandbox names exactly the two share roots and nothing above them.
        profile = case["profileText"]
        hosts = str(Path(case["readOnlyPath"]).parent)
        checks.require(f'(subpath "{case["readOnlyPath"]}")' in profile
                       and f'(subpath "{case["readWritePath"]}")' in profile,
                       f"{name} profile names both roots")
        checks.require(f'(subpath "{hosts}")' not in profile
                       and case["sentinelPath"] not in profile, f"{name} profile not widened")
        checks.require(f'(allow file-read* file-test-existence (subpath "{case["readOnlyPath"]}"))'
                       in profile, f"{name} RO root read-only in profile")

    replacement = report["replacement"]
    checks.require(replacement["operationState"] == "failed"
                   and replacement["operationErrorCode"] == "GRANT_REQUIRED",
                   "replaced source refused with GRANT_REQUIRED")
    checks.require(not replacement["runExists"] and not replacement["runDirectoryExists"],
                   "replaced source never reached worker authority")
    checks.require(replacement["replacementEntries"] == []
                   and replacement["originalEntries"] == ["original.txt"],
                   "neither directory modified")
    print(f"W05B1 validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
