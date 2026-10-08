#!/usr/bin/env python3
"""Independent checks over scripts/test-r02b.sh evidence (R02B).

  validate_r02b.py EVIDENCE UNPACKED_PREFIX
"""
import base64
import hashlib
import json
import re
import sys
import tarfile
from pathlib import Path

APACHE_SHA256 = "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"
VERSION = "0.0.0-test"
REQUIRED = ["bin/koala", "bin/koala-transfer", "libexec/koala/koala-manager",
            "libexec/koala/KoalaNet.app/Contents/Info.plist", "libexec/koala/KoalaNet.app/Contents/MacOS/koala-net",
            "libexec/koala/KoalaImageExtractor.app/Contents/Info.plist",
            "libexec/koala/KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor",
            "share/koala/entitlements/koala-worker.entitlements",
            "share/koala/entitlements/koala-image-extractor.entitlements",
            "share/koala/entitlements/koala-net.entitlements", "LICENSE", "NOTICE"]


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main():
    evidence, prefix = Path(sys.argv[1]), Path(sys.argv[2])
    cases, release = evidence / "cases", evidence / "release"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"R02B validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name): return text(f"{name}.exit").strip()

    def both(name): return text(f"{name}.out") + text(f"{name}.err")

    archive_name = f"koala-{VERSION}-darwin-arm64.tar.gz"
    archive = release / archive_name

    # AC1: one command, twice; a stable archive with the R02A layout.
    require(code("package-1") == "0" and code("package-2") == "0", f"packaging: {both('package-1')[-800:]}")
    digest = sha256(archive)
    require((release / f"{archive_name}.sha256").read_text() == f"{digest}  {archive_name}\n", "the checksum file")

    def entries(path):
        with tarfile.open(path) as tar:
            return [(m.name, m.mode, m.uid, m.gid, m.uname, m.gname, m.mtime, m.type) for m in tar.getmembers()]
    first, second = entries(archive), entries(release / f"second-{archive_name}")
    require([e[:2] for e in first] == [e[:2] for e in second], "both archives list the same entries and modes")
    require(all(e[0] == f"koala-{VERSION}" or e[0].startswith(f"koala-{VERSION}/") for e in first),
            "one top-level folder koala-VERSION/")
    require(all(e[2:7] == (0, 0, "", "", 1_759_276_800) for e in first), "owners 0, no names, a fixed mtime")
    require(all(e[7] in (tarfile.REGTYPE, tarfile.DIRTYPE) for e in first), "only files and folders (no links)")
    require(text("symlinks.txt").strip() == "", "no symlinks after unpacking")
    names = {e[0] for e in first}
    require(all(f"koala-{VERSION}/{p}" in names for p in REQUIRED), "every R02A payload file is archived")
    (evidence / "byte-identical.txt").write_text(str(digest == sha256(release / f"second-{archive_name}")) + "\n")

    manifest = json.loads((prefix / "share/koala/install.json").read_text())
    reference = (evidence / "reference.txt").read_text().strip()
    trust = json.loads((evidence / "trust.json").read_text())
    require(manifest["version"] == VERSION and manifest["runtime"] == {"reference": reference}
            and manifest["trust"] == trust and manifest["schemaVersion"] == 1, f"install.json header: {manifest}")
    files = {str(p.relative_to(prefix)) for p in prefix.rglob("*") if p.is_file()} - {"share/koala/install.json"}
    require(set(manifest["files"]) == files, f"install.json lists exactly the files: {set(manifest['files']) ^ files}")
    require(all(sha256(prefix / p) == h for p, h in manifest["files"].items()), "every install.json hash matches")
    require(sha256(prefix / "LICENSE") == APACHE_SHA256, "LICENSE is the Apache-2.0 text")
    notice = (prefix / "NOTICE").read_text()
    for component in ("swift-nio ", "containerization ", "gvisor.dev/gvisor ", "Go standard library and runtime go1."):
        require(component in notice, f"NOTICE credits {component.strip()}")
    for name, identifier, entitlement in [("koala", "dev.koala.cli", None), ("koala-transfer", "dev.koala.transfer", None),
                                          ("koala-manager", "dev.koala.manager", "com.apple.security.virtualization"),
                                          ("KoalaNet.app", "dev.koala.network-helper", "com.apple.security.network.server"),  # C06A
                                          ("KoalaImageExtractor.app", "dev.koala.image-extractor", "<dict>")]:
        signed = text(f"sign-{name}.txt")
        require("verify-ok" in signed and f"Identifier={identifier}" in signed
                and ((entitlement is None and "<key>" not in signed) or (entitlement is not None and entitlement in signed)),
                f"{name} as unpacked: {signed}")

    # AC3: formula and notes.
    formula = (release / "koala.rb").read_text()
    require(code("ruby-c") == "0" and "Syntax OK" in text("ruby-c.out"), f"ruby -c: {text('ruby-c.out')}")
    url = f"https://github.com/example/koala-releases/releases/download/v{VERSION}/{archive_name}"
    require(f'url "{url}"' in formula and f'sha256 "{digest}"' in formula and 'license "Apache-2.0"' in formula
            and "depends_on macos: :tahoe" in formula and "depends_on arch: :arm64" in formula
            and "koala system install" in formula and "koala system uninstall" in formula, "the formula's fields and caveats")
    notes = (release / "RELEASE_NOTES.md").read_text()
    fingerprint = hashlib.sha256(base64.b64decode(next(iter(trust.values())))).hexdigest()
    for needle in ("preview release", "(S02)", "S03, S04, R03", "**lean** runtime", "is **not** included",
                   "com.apple.quarantine", "never removes the attribute", "ad-hoc signed, not\nsigned with an Apple Developer ID", digest, fingerprint, reference,
                   "brew install example/koala/koala", "Apache License, Version 2.0"):
        require(needle in notes, f"the notes say {needle!r}")
    require(not re.search(r"@[A-Z_]+@", formula + notes), "no placeholder is left")

    # AC2: the unpacked archive installs, runs a job and purges.
    require(text("version.out").strip() == f"koala {VERSION}", f"--version: {both('version')}")
    install = json.loads(text("install.out") or "{}")
    require(code("install") == "0" and install.get("action") == "installed" and install.get("version") == VERSION,
            f"install from the archive: {both('install')}")
    require(code("run") == "0" and "r02b-run-ok" in text("run.out"), f"a job runs: {both('run')}")
    require(code("purge") == "0" and text("after-purge.txt").strip() == "absent", f"purge: {both('purge')}")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"R02B validation passed: {count} checks")


if __name__ == "__main__":
    main()
