#!/usr/bin/env python3
"""R02B: the pieces of a release archive that package-release.sh assembles.

  install-json PREFIX VERSION REFERENCE TRUST   write PREFIX/share/koala/install.json
  notice ROOT CHECKOUTS GOMODCACHE OUT          third-party licences of the shipped binaries
  archive STAGE TOPLEVEL OUT                    a deterministic .tar.gz of STAGE/TOPLEVEL
  render TEMPLATE OUT KEY=VALUE...              replace @KEY@ placeholders
  self-contained PREFIX                         refuse a Mach-O that names a .bundle (R02K)
"""
import gzip
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
from pathlib import Path

MANIFEST = "share/koala/install.json"
VERSION = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
FIXED_MTIME = 1_759_276_800  # 2025-10-01T00:00:00Z: archive entries carry no build time


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def install_json(prefix, version, reference, trust):
    if not VERSION.match(version):
        raise SystemExit(f"version {version!r}: 1-64 of A-Z a-z 0-9 . _ -, starting alphanumeric")
    if not re.match(r"^[^/@]+/[^@]+@sha256:[0-9a-f]{64}$", reference):
        raise SystemExit(f"runtime reference {reference!r} must be REGISTRY/REPOSITORY@sha256:DIGEST")
    keys = json.load(open(trust))
    if not keys or not all(isinstance(v, str) for v in keys.values()):
        raise SystemExit("trust file: {keyId: base64 public key}")
    root = Path(prefix)
    files = {}
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root).as_posix()
        if path.is_symlink():
            raise SystemExit(f"symlink in the payload: {relative}")
        if path.is_file() and relative != MANIFEST:
            files[relative] = sha256(path)
    document = {"schemaVersion": 1, "version": version, "files": files,
                "runtime": {"reference": reference}, "trust": keys}
    target = root / MANIFEST
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(document, sort_keys=True, separators=(",", ":")) + "\n")
    os.chmod(target, 0o644)


def licence_file(directory):
    for name in ("LICENSE", "LICENSE.txt", "LICENSE.md", "COPYING", "LICENCE"):
        if (directory / name).is_file():
            return directory / name
    return None


def go_escape(path):
    return re.sub(r"[A-Z]", lambda m: "!" + m.group(0).lower(), path)


def notice(root, checkouts, gomodcache, out):
    root, checkouts, gomodcache = Path(root).resolve(), Path(checkouts).resolve(), Path(gomodcache).resolve()
    entries = []
    for pin in json.load(open(root / "Package.resolved"))["pins"]:
        state = pin["state"]
        licence = licence_file(checkouts / pin["identity"])
        if licence is None:
            raise SystemExit(f"no licence file for Swift package {pin['identity']}")
        entries.append((pin["identity"], state.get("version") or state.get("revision"), pin["location"], licence))
    listing = subprocess.run(
        ["go", "-C", str(root / "NetworkHelper"), "list", "-mod=readonly", "-deps",
         "-f", "{{with .Module}}{{if .Version}}{{.Path}} {{.Version}}{{end}}{{end}}", "./cmd/koala-net"],
        capture_output=True, text=True,
        env={**os.environ, "GOMODCACHE": str(gomodcache), "GOFLAGS": "-mod=readonly"})
    if listing.returncode != 0:
        raise SystemExit(f"go list failed: {listing.stderr.strip()}")
    listing = listing.stdout
    for line in sorted({line.strip() for line in listing.splitlines() if line.strip()}):
        path, version = line.split()
        licence = licence_file(gomodcache / f"{go_escape(path)}@{version}")
        if licence is None:
            raise SystemExit(f"no licence file for Go module {path}@{version}")
        entries.append((path, version, f"https://{path}", licence))
    # The Go standard library and runtime are compiled into koala-net too.
    goroot = subprocess.run(["go", "env", "GOROOT"], capture_output=True, text=True, check=True).stdout.strip()
    goversion = subprocess.run(["go", "env", "GOVERSION"], capture_output=True, text=True, check=True).stdout.strip()
    licence = licence_file(Path(goroot))
    if licence is None:
        raise SystemExit(f"no licence file in GOROOT {goroot}")
    entries.append(("Go standard library and runtime", goversion, "https://go.dev", licence))
    with open(out, "w") as handle:
        handle.write("Koala\nCopyright the Koala authors. Licensed under the Apache License, Version 2.0 (LICENSE).\n\n")
        handle.write("The Koala binaries include the following third-party software. Swift packages are\n"
                     "every package resolved for the build (a superset of what is linked); Go modules and\n"
                     "the Go standard library are those linked into koala-net. The Swift runtime and\n"
                     "Foundation are part of macOS and are not shipped.\n")
        for name, version, location, licence in entries:
            handle.write(f"\n{'=' * 78}\n{name} {version}\n{location}\n{'=' * 78}\n\n")
            handle.write(licence.read_text(errors="replace").rstrip() + "\n")
    os.chmod(out, 0o644)
    print(f"{len(entries)} third-party components")


def archive(stage, toplevel, out):
    stage = Path(stage)
    paths = [stage / toplevel] + sorted((stage / toplevel).rglob("*"))
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for path in paths:
            info = tar.gettarinfo(str(path), arcname=path.relative_to(stage).as_posix())
            if info.issym() or info.islnk():
                raise SystemExit(f"links are not archived: {path}")
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = FIXED_MTIME
            info.mode = 0o755 if info.isdir() or info.mode & 0o100 else 0o644
            info.pax_headers = {}
            if info.isfile():
                with open(path, "rb") as handle:
                    tar.addfile(info, handle)
            else:
                tar.addfile(info)
    with open(out, "wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=9) as compressed:
            compressed.write(buffer.getvalue())
    digest = sha256(out)
    Path(f"{out}.sha256").write_text(f"{digest}  {Path(out).name}\n")
    print(digest)


MACH_O = (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")
BUNDLE_NAME = re.compile(rb"[\x20-\x7e]*\.bundle(?![\x20-\x7e])")


def self_contained(prefix):
    """R02K: a SwiftPM resource accessor names its bundle, and on another Mac
    neither the bundle nor the build path it falls back to exists (a
    fatalError). Shipped binaries must name no bundle at all."""
    found, scanned = [], 0
    for path in sorted(Path(prefix).rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with open(path, "rb") as handle:
            if handle.read(4) not in MACH_O:
                continue
            handle.seek(0)
            data = handle.read()
        scanned += 1
        found += [f"{path.relative_to(prefix)}: {m.decode()}" for m in sorted(set(BUNDLE_NAME.findall(data)))]
    if found:
        raise SystemExit("binaries that load a resource bundle cannot run on another Mac:\n  " + "\n  ".join(found))
    print(f"{scanned} Mach-O files name no resource bundle")


def render(template, out, pairs):
    text = Path(template).read_text()
    for pair in pairs:
        key, _, value = pair.partition("=")
        text = text.replace(f"@{key}@", value)
    left = re.findall(r"@[A-Z_]+@", text)
    if left:
        raise SystemExit(f"unreplaced placeholders in {template}: {sorted(set(left))}")
    Path(out).write_text(text)


def main():
    command, arguments = sys.argv[1], sys.argv[2:]
    if command == "install-json": install_json(*arguments)
    elif command == "notice": notice(*arguments)
    elif command == "archive": archive(*arguments)
    elif command == "render": render(arguments[0], arguments[1], arguments[2:])
    elif command == "self-contained": self_contained(*arguments)
    else: raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
