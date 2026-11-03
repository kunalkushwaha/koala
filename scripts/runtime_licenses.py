#!/usr/bin/env python3
"""Licence inventories for a runtime build (R01B).

  runtime_licenses.py OUT [ROOT_TAR]
  runtime_licenses.py --linux OUT ROOT_TAR     (L05C: a Linux runtime build)

Writes OUT/content/licenses-full.json and licenses-lean.json. ROOT_TAR
(default .artifacts/f08/downloads/ubuntu-24.04-full-arm64-v1.tar) is the
exported full root; it is used only if its content manifest equals
OUT/content/full-root.tsv, so the inventory describes exactly that build.
"""
import hashlib
import json
import posixpath
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import runtime_provenance  # noqa: E402

ROOT = SCRIPT_DIR.parent
# Docker's packages ship no copyright file; their upstream licence is recorded
# here explicitly (reviewed in R01B).
UPSTREAM = {
    "docker-ce": "Apache-2.0", "docker-ce-cli": "Apache-2.0", "docker-buildx-plugin": "Apache-2.0",
}
STATIC = {
    "koala-guest-helpers": {"licenses": ["Apache-2.0"], "source": "Experiments/F08/Guest/*.c (this repository)"},
    "vminitd-vmexec": {"licenses": ["Apache-2.0"], "source": "apple/containerization (vminit image)"},
}


def resolve(members, path, depth=0):
    """Follow symlinks inside the tar for an absolute path."""
    if depth > 16:
        return None
    parts = path.strip("/").split("/")
    for index in range(1, len(parts) + 1):
        prefix = "/".join(parts[:index])
        member = members.get(prefix)
        if member is not None and member.issym():
            target = member.linkname
            base = posixpath.dirname(prefix)
            joined = posixpath.normpath(target if target.startswith("/") else posixpath.join("/" + base, target))
            rest = "/".join(parts[index:])
            return resolve(members, posixpath.join(joined, rest) if rest else joined, depth + 1)
    return members.get(path.strip("/"))


def dep5_licenses(text):
    names = []
    for line in text.splitlines():
        if line.startswith("License:"):
            value = line[len("License:"):].strip()
            if value and value not in names:
                names.append(value)
    return names


# L05C: what differs in a Linux runtime build (linux/amd64, L02's recipes).
LINUX = {
    "arch": "amd64",
    "kernel": {"licenses": ["GPL-2.0-only"],
               "source": "Linux 6.18.60, containerization 0.47.0 config-x86_64 and Koala's fragment "
                         "(Experiments/L02/build-kernel.sh)"},
    # R05B1: the lean profile's own kernel.
    "lean-kernel": {"licenses": ["GPL-2.0-only"],
                    "source": "Linux 6.18.60 (kernel.org), allnoconfig with Kata Containers 3.17.0's config "
                              "fragments (Apache-2.0, Experiments/L02/kernel/kata-3.17.0) and Koala's "
                              "kernel-lean-x86_64.fragment (Experiments/L02/build-lean-kernel.sh)"},
    "vminitd": {"licenses": ["Apache-2.0"],
                "source": "apple/containerization 0.47.0, built from source (Experiments/L02/build-initfs.sh)"},
}


def full_inventory(out, tar_path, linux=False):
    with tempfile.TemporaryDirectory() as scratch:
        check = Path(scratch) / "root.tsv"
        runtime_provenance.tar_manifest(tar_path, check)
        if check.read_text() != (out / "content" / "full-root.tsv").read_text():
            raise SystemExit(f"{tar_path} is not the root of {out} (content manifests differ)")
    packages = []
    with tarfile.open(tar_path) as archive:
        members = {member.name.lstrip("./"): member for member in archive.getmembers()}
        for line in (out / "full" / "package-lock.txt").read_text().splitlines():
            name, version, arch = line.split("\t")
            entry = {"package": name, "version": version, "architecture": arch}
            member = resolve(members, f"/usr/share/doc/{name.split(':')[0]}/copyright")
            if (member is None or not member.isfile()) and name in UPSTREAM:
                entry["licenses"], entry["copyright"] = [UPSTREAM[name]], None
                entry["note"] = "no copyright file in the package; upstream licence recorded in runtime_licenses.py"
            elif member is None or not member.isfile():
                entry["licenses"], entry["copyright"] = ["unknown"], None
            else:
                data = archive.extractfile(member).read()
                entry["copyright"] = {"path": "/" + member.name.lstrip("./"),
                                      "sha256": hashlib.sha256(data).hexdigest()}
                entry["licenses"] = dep5_licenses(data.decode(errors="replace")) or ["see-copyright"]
            packages.append(entry)
    provenance = json.loads((out / "provenance.json").read_text())
    alpine = next(item for item in provenance["inputs"] if item["name"] == "lean-base-image")["reference"]
    kernel = LINUX["kernel"] if linux else {"licenses": ["GPL-2.0-only"], "source": "Linux 6.18.60 (kernel.org), containerization 0.47.0 config-arm64 (scripts/prepare-f08-kernel.sh)"}
    return {
        "schemaVersion": 1, "profile": "full",
        "packages": packages,
        "components": {
            "linux-kernel": kernel,
            "control-base-alpine": {"licenses": "see packages", "source": alpine,
                                    "packages": alpine_packages(alpine, LINUX["arch"] if linux else "arm64")},
            **static(linux),
        },
    }


def static(linux):
    return {**STATIC, "vminitd-vmexec": LINUX["vminitd"]} if linux else STATIC


def alpine_packages(reference, arch="arm64"):
    text = subprocess.run(["docker", "run", "--rm", "--platform", f"linux/{arch}", reference,
                           "cat", "/lib/apk/db/installed"], capture_output=True, text=True, check=True).stdout
    packages = []
    for block in text.strip().split("\n\n"):
        fields = dict(line.split(":", 1) for line in block.splitlines() if len(line) > 2 and line[1] == ":")
        packages.append({"package": fields.get("P"), "version": fields.get("V"), "licenses": [fields.get("L")]})
    return packages


def lean_inventory(out, linux=False):
    packages = {row.split("\t")[0]: row.split("\t")[1]
                for row in (out / "content" / "guest-tools-packages.tsv").read_text().splitlines() if row}
    return {
        "schemaVersion": 1, "profile": "lean",
        "components": {
            # R05B1 (MAC08): our own lean kernel on both platforms.
            "linux-kernel": LINUX["lean-kernel"] if linux else {
                "licenses": ["GPL-2.0-only"],
                "source": "Linux 6.18.60 (kernel.org), allnoconfig with Kata Containers 3.17.0's config "
                          "fragments (Apache-2.0, Experiments/L02/kernel/kata-3.17.0) and Koala's "
                          "kernel-lean-arm64.fragment (Experiments/L02/build-lean-kernel.sh arm64)"},
            "busybox": {"licenses": ["GPL-2.0-only"],
                        "source": f"Ubuntu busybox-static {packages.get('busybox-static')}"},
            **static(linux),
        },
    }


def main():
    arguments = sys.argv[1:]
    linux = arguments[:1] == ["--linux"]
    arguments = arguments[1:] if linux else arguments
    if len(arguments) not in ((2,) if linux else (1, 2)):
        raise SystemExit(__doc__)
    out = Path(arguments[0])
    tar_path = Path(arguments[1]) if len(arguments) == 2 else ROOT / ".artifacts/f08/downloads/ubuntu-24.04-full-arm64-v1.tar"
    full = full_inventory(out, tar_path, linux)
    for name, inventory in (("full", full), ("lean", lean_inventory(out, linux))):
        target = out / "content" / f"licenses-{name}.json"
        target.write_text(json.dumps(inventory, indent=2, sort_keys=True) + "\n")
    unknown = [p["package"] for p in full["packages"] if p["licenses"] == ["unknown"]]
    print(f"licences: {len(full['packages'])} full-root packages; "
          f"{sum(1 for p in full['packages'] if p['licenses'] not in (['unknown'], ['see-copyright']))} with DEP-5 names; "
          f"unknown: {unknown}", file=sys.stderr)


if __name__ == "__main__":
    main()
