#!/usr/bin/env python3
"""Provenance and content manifests for scripts/build-runtime.sh (R01A).

  runtime_provenance.py tar-manifest TAR OUTPUT
      One line per tar entry: path, type, mode, uid, gid, size, then the
      SHA-256 (files) or link target (links). Times are left out.
  runtime_provenance.py record OUT
      Write OUT/provenance.json: every pinned input with its digest, the build
      environment and every output's digest and size.
  runtime_provenance.py record-linux OUT
      The same for scripts/build-runtime-linux.sh (L05C): L02's recipes, the
      amd64 lock, vminitd built from source.
"""
import hashlib
import json
import platform
import re
import subprocess
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GUEST = ROOT / "Experiments" / "F08" / "Guest"
TYPES = {tarfile.REGTYPE: "file", tarfile.AREGTYPE: "file", tarfile.DIRTYPE: "dir",
         tarfile.SYMTYPE: "symlink", tarfile.LNKTYPE: "hardlink", tarfile.CHRTYPE: "char",
         tarfile.BLKTYPE: "block", tarfile.FIFOTYPE: "fifo"}


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def tar_manifest(tar_path, output):
    rows = []
    with tarfile.open(tar_path) as archive:
        for member in archive:
            kind = TYPES.get(member.type, f"type-{member.type!r}")
            if member.isfile():
                digest = hashlib.sha256()
                handle = archive.extractfile(member)
                for block in iter(lambda: handle.read(1 << 20), b""):
                    digest.update(block)
                detail = digest.hexdigest()
            elif member.issym() or member.islnk():
                detail = member.linkname
            elif member.ischr() or member.isblk():
                detail = f"{member.devmajor}:{member.devminor}"
            else:
                detail = "-"
            path = "/" + member.name.lstrip("./")
            rows.append(f"{path}\t{kind}\t{member.mode:04o}\t{member.uid}\t{member.gid}\t{member.size}\t{detail}")
    Path(output).write_text("\n".join(sorted(rows)) + "\n")
    print(f"{output}: {len(rows)} entries", file=sys.stderr)


def assignments(path):
    """KEY="value" assignments in a shell script."""
    return dict(re.findall(r'^([A-Z0-9_]+)="([^"$]*)"', Path(path).read_text(), re.M))


def run(*command):
    try:
        return subprocess.run(command, capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None


def tree_digest(directory, skip=("debs",)):
    """SHA-256 over sorted "path<TAB>sha256" lines of a directory's files."""
    lines = []
    for path in sorted(Path(directory).rglob("*")):
        relative = path.relative_to(directory)
        if path.is_file() and relative.parts[0] not in skip and path.name != ".DS_Store":
            lines.append(f"{relative}\t{sha256_file(path)}")
    return hashlib.sha256(("\n".join(lines) + "\n").encode()).hexdigest(), len(lines)


def record(out):
    out = Path(out)
    kernel = assignments(ROOT / "scripts" / "prepare-f08-kernel.sh")
    artifacts = (ROOT / "Experiments/F02/Sources/KoalaF02Core/Artifacts.swift").read_text()
    pinned_refs = dict(re.findall(r'default(Vminit|Base) =\s*"([^"]+)"', artifacts))
    lean_manifest = json.loads((out / "lean" / "manifest.json").read_text())
    base_image = re.search(r"^ARG UBUNTU_IMAGE=(\S+)$", (GUEST / "Dockerfile").read_text(), re.M).group(1)
    lock = GUEST / "runtime-packages.lock"
    lock_entries = [line for line in lock.read_text().splitlines() if line and not line.startswith("#")]
    context_digest, context_files = tree_digest(GUEST)
    # R05B1 on the Mac (MAC08): the lean kernel is our own, as on Linux.
    l02 = ROOT / "Experiments" / "L02"
    lean_kernel = assignments(l02 / "build-lean-kernel.sh")
    mac_pins = dict(re.findall(r'^([A-Z_]+)="([^"$]*)"', (ROOT / "scripts" / "build-runtime.sh").read_text(), re.M))
    kata_fragments_digest, kata_fragments_files = tree_digest(l02 / "kernel" / "kata-3.17.0")
    inputs = [
        {"name": "lean-kernel-source", "url": lean_kernel["SOURCE_URL"], "sha256": lean_kernel["SOURCE_SHA"]},
        {"name": "lean-kernel-fragments", "path": "Experiments/L02/kernel/kata-3.17.0 (Kata Containers 3.17.0, "
         "commit a897bce29f3c79917a1508c958ebf0f57ea8dc2d, Apache-2.0)",
         "sha256": kata_fragments_digest, "files": kata_fragments_files},
        # The same names as the Linux record (recipe-FILE), so compare is symmetric.
        *({"name": f"recipe-{name}", "path": f"Experiments/L02/{name}", "sha256": sha256_file(l02 / name)}
          for name in ["build-lean-kernel.sh", "kernel-lean-arm64.fragment"]),
        # R05B4A (MAC10): the images' normalizer is part of the recipe, as on Linux.
        {"name": "recipe-ext4_normalize.py", "path": "scripts/ext4_normalize.py",
         "sha256": sha256_file(ROOT / "scripts" / "ext4_normalize.py")},
        {"name": "lean-kernel-output", "sha256": mac_pins["LEAN_KERNEL_OUTPUT_SHA"],
         "note": "pinned output digest (R05B1, MAC08); the build fails unless the lean kernel matches it"},
        {"name": "vminit-image", "reference": pinned_refs["Vminit"],
         "sha256": pinned_refs["Vminit"].split("@sha256:")[-1]},
        {"name": "lean-base-image", "reference": pinned_refs["Base"],
         "sha256": pinned_refs["Base"].split("@sha256:")[-1]},
        {"name": "full-kernel-source", "url": kernel["SOURCE_URL"], "sha256": kernel["SOURCE_SHA"]},
        {"name": "full-kernel-config", "sha256": kernel["CONFIG_SHA"]},
        {"name": "full-kernel-build-script", "sha256": kernel["BUILD_SHA"]},
        {"name": "full-kernel-builder-dockerfile", "sha256": kernel["DOCKERFILE_SHA"]},
        {"name": "full-kernel-builder-sources-list", "sha256": kernel["SOURCES_LIST_SHA"]},
        {"name": "full-kernel-output", "sha256": kernel["OUTPUT_SHA"],
         "note": "pinned output digest; a reused cached kernel is checked against it"},
        {"name": "ubuntu-base-image", "reference": base_image, "sha256": base_image.split("@sha256:")[-1]},
        {"name": "package-lock", "path": str(lock.relative_to(ROOT)), "sha256": sha256_file(lock),
         "packages": len(lock_entries)},
        {"name": "docker-apt-key", "path": "Experiments/F08/Guest/docker.asc",
         "sha256": sha256_file(GUEST / "docker.asc")},
        {"name": "guest-build-context", "path": "Experiments/F08/Guest (without debs/)",
         "sha256": context_digest, "files": context_files},
        {"name": "dependency-pins", "path": "config/dependencies.lock.json",
         "sha256": sha256_file(ROOT / "config" / "dependencies.lock.json")},
    ]
    outputs = []
    for directory in ("lean", "full", "guest-tools"):
        for path in sorted((out / directory).rglob("*")):
            if path.is_file():
                outputs.append({"path": str(path.relative_to(out)), "sha256": sha256_file(path),
                                "sizeBytes": path.stat().st_size})
    status = run("git", "-C", str(ROOT), "status", "--porcelain")
    provenance = {
        "schemaVersion": 1,
        "task": "R01A",
        "inputs": inputs,
        "leanRecorded": {"vminitDigest": lean_manifest.get("vminitDigest"),
                         "baseDigest": lean_manifest.get("baseDigest"),
                         "kernelSHA256": lean_manifest.get("kernelSHA256")},
        "environment": {
            "macOS": run("sw_vers", "-productVersion"), "machine": platform.machine(),
            "docker": run("docker", "version", "--format", "{{.Server.Version}}"),
            "swift": (run("xcrun", "swift", "--version") or "").splitlines()[0:1],
            "gitCommit": run("git", "-C", str(ROOT), "rev-parse", "HEAD"),
            "gitDirty": bool(status),
        },
        "outputs": outputs,
    }
    (out / "provenance.json").write_text(json.dumps(provenance, indent=2, sort_keys=True) + "\n")
    print(f"{out / 'provenance.json'}: {len(inputs)} inputs, {len(outputs)} outputs", file=sys.stderr)


def record_linux(out):
    out = Path(out)
    l02 = ROOT / "Experiments" / "L02"
    kernel = assignments(l02 / "build-kernel.sh")
    lean_kernel = assignments(l02 / "build-lean-kernel.sh")
    initfs = assignments(l02 / "build-initfs.sh")
    build = (ROOT / "scripts" / "build-runtime-linux.sh").read_text()
    pins = dict(re.findall(r'^([A-Z_]+)="([^"$]*)"', build, re.M))
    builders = dict(re.findall(r'^(BUILDER|SWIFT)="([^"]+)"', (l02 / "build-kernel.sh").read_text(), re.M))
    initfs_builder = re.search(r'^BUILDER="([^"]+)"', (l02 / "build-initfs.sh").read_text(), re.M).group(1)
    lean = json.loads((out / "lean" / "manifest.json").read_text())
    base_image = re.search(r"^ARG UBUNTU_IMAGE=(\S+)$", (GUEST / "Dockerfile").read_text(), re.M).group(1)
    lock = GUEST / "runtime-packages-amd64.lock"
    lock_entries = [line for line in lock.read_text().splitlines() if line and not line.startswith("#")]
    context_digest, context_files = tree_digest(GUEST)
    rootpack_digest, rootpack_files = tree_digest(l02 / "RootPack", skip=(".build",))
    recipes = ["build-kernel.sh", "kernel-x86_64.fragment", "build-lean-kernel.sh", "kernel-lean-x86_64.fragment",
               "build-initfs.sh", "build-full-root.sh"]
    kata_fragments_digest, kata_fragments_files = tree_digest(l02 / "kernel" / "kata-3.17.0")
    inputs = [
        {"name": "kernel-source", "url": kernel["SOURCE_URL"], "sha256": kernel["SOURCE_SHA"]},
        {"name": "kernel-config", "path": "containerization 0.47.0 kernel/config-x86_64", "sha256": kernel["CONFIG_SHA"]},
        {"name": "kernel-build-script", "path": "containerization 0.47.0 kernel/build.sh", "sha256": kernel["BUILD_SHA"]},
        {"name": "kernel-builder-image", "reference": builders["BUILDER"], "sha256": builders["BUILDER"].split("@sha256:")[-1]},
        {"name": "kernel-output", "sha256": pins["KERNEL_OUTPUT_SHA"],
         "note": "the full profile's kernel: pinned output digest (L02B); the build fails unless it matches"},
        # R05B1: the lean profile's own kernel.
        {"name": "lean-kernel-source", "url": lean_kernel["SOURCE_URL"], "sha256": lean_kernel["SOURCE_SHA"]},
        {"name": "lean-kernel-fragments", "path": "Experiments/L02/kernel/kata-3.17.0 (Kata Containers 3.17.0, "
         "commit a897bce29f3c79917a1508c958ebf0f57ea8dc2d, Apache-2.0)",
         "sha256": kata_fragments_digest, "files": kata_fragments_files},
        {"name": "lean-kernel-output", "sha256": pins["LEAN_KERNEL_OUTPUT_SHA"],
         "note": "pinned output digest (R05B1); the build fails unless the lean kernel matches it"},
        {"name": "containerization-source", "commit": pins["ADAPTER_COMMIT"],
         "url": "https://github.com/apple/containerization.git (tag 0.47.0)",
         "note": "the guest agent's source (GuestAdapter.commit), cloned into its own volume; "
                 "the build checks its HEAD"},
        {"name": "vminitd-builder-image", "reference": initfs_builder, "sha256": initfs_builder.split("@sha256:")[-1]},
        {"name": "static-linux-sdk", "url": initfs["SDK_URL"], "sha256": initfs["SDK_SHA"]},
        {"name": "vminitd-makefile", "sha256": initfs["MAKEFILE_SHA"]},
        {"name": "initfs-script", "sha256": initfs["INITFS_SCRIPT_SHA"]},
        {"name": "vminitd-build", "sha256": lean["vminitdSHA256"],
         "note": "built from containerization-source here (Apple's vminit image is arm64 only); "
                 "two builds must agree (validate_r01a.py compare)"},
        {"name": "lean-base-image", "reference": pins["ALPINE"], "sha256": pins["ALPINE"].split("@sha256:")[-1],
         "platformManifest": lean["basePlatformDigest"], "layers": lean["baseLayers"]},
        {"name": "ubuntu-base-image", "reference": base_image, "sha256": base_image.split("@sha256:")[-1]},
        {"name": "package-lock", "path": str(lock.relative_to(ROOT)), "sha256": sha256_file(lock),
         "packages": len(lock_entries)},
        {"name": "docker-apt-key", "path": "Experiments/F08/Guest/docker.asc",
         "sha256": sha256_file(GUEST / "docker.asc")},
        {"name": "guest-build-context", "path": "Experiments/F08/Guest (without debs/)",
         "sha256": context_digest, "files": context_files},
        {"name": "rootpack-source", "path": "Experiments/L02/RootPack", "sha256": rootpack_digest, "files": rootpack_files},
        {"name": "swift-image", "reference": pins["SWIFT"], "sha256": pins["SWIFT"].split("@sha256:")[-1]},
        *({"name": f"recipe-{name}", "path": f"Experiments/L02/{name}", "sha256": sha256_file(l02 / name)} for name in recipes),
        # R05B4A: the images' normalizer is part of the recipe.
        {"name": "recipe-ext4_normalize.py", "path": "scripts/ext4_normalize.py",
         "sha256": sha256_file(ROOT / "scripts" / "ext4_normalize.py")},
        {"name": "dependency-pins", "path": "config/dependencies.lock.json",
         "sha256": sha256_file(ROOT / "config" / "dependencies.lock.json")},
    ]
    outputs = []
    for directory in ("lean", "full", "guest-tools"):
        for path in sorted((out / directory).rglob("*")):
            if path.is_file():
                outputs.append({"path": str(path.relative_to(out)), "sha256": sha256_file(path),
                                "sizeBytes": path.stat().st_size})
    status = run("git", "-C", str(ROOT), "status", "--porcelain")
    release = dict(line.split("=", 1) for line in Path("/etc/os-release").read_text().splitlines() if "=" in line)
    provenance = {
        "schemaVersion": 1,
        "task": "L05C",
        "platform": "linux/amd64",
        "inputs": inputs,
        "leanRecorded": {"vminitdSHA256": lean["vminitdSHA256"], "baseDigest": lean["baseDigest"],
                         "kernelSHA256": lean["kernelSHA256"]},
        "environment": {
            "os": release.get("PRETTY_NAME", "").strip('"'), "kernel": platform.release(),
            "machine": platform.machine(),
            "docker": run("docker", "version", "--format", "{{.Server.Version}}"),
            "gitCommit": run("git", "-C", str(ROOT), "rev-parse", "HEAD"),
            "gitDirty": bool(status),
        },
        "outputs": outputs,
    }
    (out / "provenance.json").write_text(json.dumps(provenance, indent=2, sort_keys=True) + "\n")
    print(f"{out / 'provenance.json'}: {len(inputs)} inputs, {len(outputs)} outputs", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "tar-manifest":
        tar_manifest(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 3 and sys.argv[1] == "record":
        record(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "record-linux":
        record_linux(sys.argv[2])
    else:
        raise SystemExit(__doc__)
