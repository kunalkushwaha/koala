#!/usr/bin/env python3
"""Independent checks over scripts/build-runtime.sh outputs (R01A).

  validate_r01a.py check OUT          one build: pins, outputs, lock coverage
  validate_r01a.py compare OUT1 OUT2  two builds: same content, apart from the
                                      reviewed allowlist (r01a-allowlist.txt)
  validate_r01a.py check-linux OUT    one Linux build (L05C, build-runtime-linux.sh):
                                      the same rules for linux/amd64
"""
import fnmatch
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOCK = ROOT / "Experiments" / "F08" / "Guest" / "runtime-packages.lock"
LINUX_LOCK = ROOT / "Experiments" / "F08" / "Guest" / "runtime-packages-amd64.lock"
ALLOWLIST = Path(__file__).resolve().parent / "r01a-allowlist.txt"
OUTPUTS = ["lean/vmlinux.container", "lean/init.ext4", "lean/base.ext4", "lean/writable.ext4",
           "lean/manifest.json", "full/vmlinux-arm64", "full/root-8192.ext4", "full/package-lock.txt"]
LINUX_OUTPUTS = ["lean/vmlinux.container", "lean/init.ext4", "lean/base.ext4", "lean/writable.ext4",
                 "lean/manifest.json", "full/vmlinux-x86_64", "full/root-8192.ext4", "full/package-lock.txt"]
TOOLS = ["busybox", "koala-exec-status", "koala-transfer", "koala-host-exec", "koala-subreaper"]
# R05B2: Linux's guest tools add koala-init (the Mac's when its VZ path uses it, #322).
LINUX_TOOLS = TOOLS + ["koala-init"]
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
            and recorded["kernelSHA256"] == inputs.get("lean-kernel-output", {}).get("sha256"),
            f"the lean build used the pinned images and its own kernel: {recorded}")
    produced = {item["path"]: item for item in provenance["outputs"]}
    # R05B2 on the Mac (MAC09): its guest tools add koala-init too.
    missing = [path for path in OUTPUTS + [f"guest-tools/{t}" for t in LINUX_TOOLS] if path not in produced]
    require(not missing, f"every output exists: missing {missing}")
    require(produced["full/vmlinux-arm64"]["sha256"] == inputs["full-kernel-output"]["sha256"],
            "the full kernel matches its pinned digest")
    require(produced["lean/vmlinux.container"]["sha256"] == inputs.get("lean-kernel-output", {}).get("sha256"),
            "the lean kernel matches its pinned digest (R05B1)")

    root = packages_and_helpers(out, LOCK, produced)
    # R05B2 (MAC09), as on Linux: a build that says its guest boots koala-init
    # first (protocol 1.1) has it in the full root and the lean init, one
    # binary, and its manifest names the init file system it ships.
    lean_manifest = json.loads((out / "lean" / "manifest.json").read_text())
    require(lean_manifest.get("guestProtocolMaximum") == {"major": 1, "minor": 1},
            f"the Mac's lean manifest declares guest protocol 1.1: {lean_manifest.get('guestProtocolMaximum')}")
    entry = root.get("/usr/sbin/koala-init")
    require(lean_manifest.get("koalaInitSHA256") == produced["guest-tools/koala-init"]["sha256"]
            and entry is not None and entry[6] == lean_manifest["koalaInitSHA256"],
            "protocol 1.1: koala-init is in the full root and the lean manifest, one binary")
    require(lean_manifest.get("initSHA256") == produced["lean/init.ext4"]["sha256"],
            "the lean manifest names the init file system the build ships (koala-init in it)")
    print(f"R01A validation passed: {count} checks ({out.name})")


def packages_and_helpers(out, lock_path, produced):
    # Lock coverage: the full root holds exactly the base image plus the root lock.
    lock = tsv(lock_path)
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
    return root


def check_linux(out):
    """L05C: one Linux build. Prints the line `koala-runtime bundle` requires."""
    out = Path(out)
    provenance = json.loads((out / "provenance.json").read_text())
    require(provenance.get("platform") == "linux/amd64", "the build is for linux/amd64")
    inputs = {item["name"]: item for item in provenance["inputs"]}
    unpinned = [n for n, i in inputs.items()
                if not re.fullmatch(r"[0-9a-f]{64}", i.get("sha256", "")) and not re.fullmatch(r"[0-9a-f]{40}", i.get("commit", ""))]
    require(not unpinned, f"every input has a SHA-256 (or a commit): {unpinned}")
    for name in ("lean-base-image", "ubuntu-base-image", "kernel-builder-image", "vminitd-builder-image", "swift-image"):
        require("@sha256:" in inputs[name]["reference"] and ":" not in inputs[name]["reference"].split("@")[0].split("/")[-1],
                f"{name} is referenced by digest only: {inputs[name]['reference']}")
    require(inputs["containerization-source"]["commit"] == "bc994b88df46207fad7775b0eabc51947e315881",
            "vminitd comes from containerization 0.47.0, the adapter Koala pins")
    recorded = provenance["leanRecorded"]
    require(recorded["vminitdSHA256"] == inputs["vminitd-build"]["sha256"]
            and recorded["baseDigest"] == "sha256:" + inputs["lean-base-image"]["sha256"]
            and recorded["kernelSHA256"] == inputs["lean-kernel-output"]["sha256"],
            f"the lean build used the recorded vminitd, the pinned base and its own kernel: {recorded}")
    produced = {item["path"]: item for item in provenance["outputs"]}
    missing = [path for path in LINUX_OUTPUTS + [f"guest-tools/{t}" for t in LINUX_TOOLS] if path not in produced]
    require(not missing, f"every output exists: missing {missing}")
    # R05B1: each profile's kernel against its own pin.
    for path, pin in (("lean/vmlinux.container", "lean-kernel-output"), ("full/vmlinux-x86_64", "kernel-output")):
        require(produced[path]["sha256"] == inputs[pin]["sha256"], f"{path} matches its pinned kernel ({pin})")
    root = packages_and_helpers(out, LINUX_LOCK, produced)
    for binary, key in (("vminitd", "vminitdSHA256"), ("vmexec", "vmexecSHA256")):
        entry = root.get(f"/usr/sbin/{binary}")  # /sbin links to usr/sbin
        lean = json.loads((out / "lean" / "manifest.json").read_text())
        require(entry is not None and entry[6] == lean[key], f"the full root's {binary} is the lean init's")
    # R05B2: a build that says its guest boots koala-init first (protocol
    # 1.1) has it in the full root, the same binary as its guest tools'.
    lean_manifest = json.loads((out / "lean" / "manifest.json").read_text())
    if lean_manifest.get("guestProtocolMaximum") == {"major": 1, "minor": 1}:
        entry = root.get("/usr/sbin/koala-init")
        require(lean_manifest.get("koalaInitSHA256") == produced["guest-tools/koala-init"]["sha256"]
                and entry is not None and entry[6] == lean_manifest["koalaInitSHA256"],
                "protocol 1.1: koala-init is in the full root and the lean manifest, one binary")
    arches = {row[2] for row in tsv(out / "full" / "package-lock.txt")}
    require(arches <= {"amd64", "all"}, f"every full-root package is amd64 or all: {sorted(arches)}")
    print(f"R01A validation passed: {count} checks ({out.name}, linux/amd64, L05C)")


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
    # L05C: a Linux build's vminitd and vmexec are built from source; Swift
    # writes per-module hashes (.swift_modhash) anew on every build. They may
    # differ only there and in the build ID: the lean records' digests without
    # those two sections must be equal (checked below), and check-linux has
    # tied the full root's copies to the lean ones.
    if (first / "lean" / "manifest.json").exists():
        leans = [json.loads((out / "lean" / "manifest.json").read_text()) for out in (first, second)]
        if all("vminitdNormalizedSHA256" in lean for lean in leans):
            for binary in ("vminitd", "vmexec"):
                key = f"{binary}NormalizedSHA256"
                require(leans[0][key] == leans[1][key],
                        f"{binary} is identical across builds apart from .swift_modhash and the build ID")
                rules.append(f"/usr/sbin/{binary}")
    unexplained = [path for path in differing if not any(fnmatch.fnmatchcase(path, rule) for rule in rules)]
    require(not unexplained, f"full-root content is identical apart from the allowlist; unexplained: {unexplained[:20]}")
    outputs = [{item["path"]: item["sha256"] for item in json.loads((out / "provenance.json").read_text())["outputs"]}
               for out in (first, second)]
    # L05C: a Linux build's kernel is full/vmlinux-x86_64, and its lean
    # init is built from source, so it is compared too.
    linux = "full/vmlinux-x86_64" in outputs[0]
    paths = (["lean/vmlinux.container", "full/vmlinux-x86_64", "full/package-lock.txt"] if linux
             else ["lean/vmlinux.container", "full/vmlinux-arm64", "full/package-lock.txt"])
    for path in paths + [f"guest-tools/{t}" for t in TOOLS]:
        require(outputs[0][path] == outputs[1][path], f"{path} is byte-identical across builds")
    if linux:
        leans = [json.loads((out / "lean" / "manifest.json").read_text()) for out in (first, second)]
        for key in ("vminitdNormalizedSHA256", "vmexecNormalizedSHA256", "basePlatformDigest"):
            require(leans[0].get(key) is not None and leans[0][key] == leans[1].get(key),
                    f"lean {key} is identical across builds")
    print(f"R01A comparison passed: {count} checks; {len(differing)} allowlisted paths differ "
          f"({first.name} vs {second.name})")
    for path in differing:
        print(f"  allowlisted: {path}")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        check(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "check-linux":
        check_linux(sys.argv[2])
    elif len(sys.argv) == 4 and sys.argv[1] == "compare":
        compare(sys.argv[2], sys.argv[3])
    else:
        raise SystemExit(__doc__)
