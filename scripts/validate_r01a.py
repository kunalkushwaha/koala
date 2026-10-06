#!/usr/bin/env python3
"""Independent checks over scripts/build-runtime.sh outputs (R01A).

  validate_r01a.py check OUT          one build: pins, outputs, lock coverage
  validate_r01a.py compare OUT1 OUT2  two builds: same content, apart from the
                                      reviewed allowlist (r01a-allowlist.txt)
"""
import fnmatch
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOCK = ROOT / "Experiments" / "F08" / "Guest" / "runtime-packages.lock"
ALLOWLIST = Path(__file__).resolve().parent / "r01a-allowlist.txt"
OUTPUTS = ["lean/vmlinux.container", "lean/init.ext4", "lean/base.ext4", "lean/writable.ext4",
           "lean/manifest.json", "full/vmlinux-arm64", "full/root-8192.ext4", "full/package-lock.txt"]
TOOLS = ["busybox", "koala-exec-status", "koala-transfer", "koala-host-exec", "koala-subreaper"]
count = 0


def require(value, message):
    global count
    count += 1
    if not value:
        raise SystemExit(f"R01A validation failed: {message}")


def tsv(path):
    return [line.split("\t") for line in Path(path).read_text().splitlines() if line and not line.startswith("#")]


def check(out):
    out = Path(out)
    provenance = json.loads((out / "provenance.json").read_text())
    inputs = {item["name"]: item for item in provenance["inputs"]}
    require(all(re.fullmatch(r"[0-9a-f]{64}", item.get("sha256", "")) for item in inputs.values()),
            f"every input has a SHA-256: {[n for n, i in inputs.items() if not re.fullmatch(r'[0-9a-f]{64}', i.get('sha256', ''))]}")
    for name in ("vminit-image", "lean-base-image", "ubuntu-base-image"):
        require("@sha256:" in inputs[name]["reference"] and ":" not in inputs[name]["reference"].split("@")[0].split("/")[-1],
                f"{name} is referenced by digest only: {inputs[name]['reference']}")
    recorded = provenance["leanRecorded"]
    require(recorded["vminitDigest"] == "sha256:" + inputs["vminit-image"]["sha256"]
            and recorded["baseDigest"] == "sha256:" + inputs["lean-base-image"]["sha256"]
            and recorded["kernelSHA256"] == inputs["lean-kernel"]["sha256"],
            f"the lean build used the pinned images and kernel: {recorded}")
    produced = {item["path"]: item for item in provenance["outputs"]}
    missing = [path for path in OUTPUTS + [f"guest-tools/{t}" for t in TOOLS] if path not in produced]
    require(not missing, f"every output exists: missing {missing}")
    require(produced["full/vmlinux-arm64"]["sha256"] == inputs["full-kernel-output"]["sha256"],
            "the full kernel matches its pinned digest")
    require(produced["lean/vmlinux.container"]["sha256"] == inputs["lean-kernel"]["sha256"],
            "the lean kernel matches its pinned digest")

    # Lock coverage: the full root holds exactly the base image plus the root lock.
    lock = tsv(LOCK)
    # A locked package may upgrade one the base image already has.
    versions = {row[0]: row[1] for row in tsv(out / "content" / "base-packages.tsv")}
    versions.update({row[1]: row[2] for row in lock if row[0] == "root"})
    expected = set(versions.items())
    actual = {(row[0], row[1]) for row in tsv(out / "full" / "package-lock.txt")}
    require(actual == expected, f"the full root's packages are the base plus the lock: "
            f"extra {sorted(actual - expected)[:5]} missing {sorted(expected - actual)[:5]}")
    tools = {row[0]: row[1] for row in tsv(out / "content" / "guest-tools-packages.tsv")}
    builder = {row[1]: row[2] for row in lock if row[0] == "builder"}
    require(all(builder.get(name) == version for name, version in tools.items()) and "busybox-static" in tools,
            f"busybox and the compiler come from the builder lock: {tools}")

    # The helpers in the full root are the ones exported to guest-tools.
    root = {row[0]: row for row in tsv(out / "content" / "full-root.tsv")}
    require(len(root) > 5000, f"the full-root content manifest is complete: {len(root)} entries")
    for tool in ("koala-exec-status", "koala-transfer", "koala-host-exec", "koala-subreaper"):
        entry = root.get(f"/usr/local/sbin/{tool}")
        require(entry is not None and entry[6] == produced[f"guest-tools/{tool}"]["sha256"],
                f"the full root's {tool} is the exported one")
    print(f"R01A validation passed: {count} checks ({out.name})")


def allowlist():
    rules = []
    for line in ALLOWLIST.read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            pattern, _, reason = line.partition("\t")
            require(reason.strip(), f"allowlist entry has a reason: {pattern}")
            rules.append(pattern)
    return rules


def compare(first, second):
    first, second = Path(first), Path(second)
    rules = allowlist()
    rows = [{row[0]: row[1:] for row in tsv(out / "content" / "full-root.tsv")} for out in (first, second)]
    differing = sorted(path for path in rows[0].keys() | rows[1].keys() if rows[0].get(path) != rows[1].get(path))
    unexplained = [path for path in differing if not any(fnmatch.fnmatchcase(path, rule) for rule in rules)]
    require(not unexplained, f"full-root content is identical apart from the allowlist; unexplained: {unexplained[:20]}")
    outputs = [{item["path"]: item["sha256"] for item in json.loads((out / "provenance.json").read_text())["outputs"]}
               for out in (first, second)]
    for path in ["lean/vmlinux.container", "full/vmlinux-arm64", "full/package-lock.txt"] + [f"guest-tools/{t}" for t in TOOLS]:
        require(outputs[0][path] == outputs[1][path], f"{path} is byte-identical across builds")
    print(f"R01A comparison passed: {count} checks; {len(differing)} allowlisted paths differ "
          f"({first.name} vs {second.name})")
    for path in differing:
        print(f"  allowlisted: {path}")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        check(sys.argv[2])
    elif len(sys.argv) == 4 and sys.argv[1] == "compare":
        compare(sys.argv[2], sys.argv[3])
    else:
        raise SystemExit(__doc__)
