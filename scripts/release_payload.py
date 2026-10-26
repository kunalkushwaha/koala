#!/usr/bin/env python3
"""R02B: the pieces of a release archive that package-release.sh assembles.

  install-json PREFIX VERSION REFERENCE TRUST...  write PREFIX/share/koala/install.json
                                                trusting every TRUST file's keys (L05D)
  notice ROOT CHECKOUTS GOMODCACHE OUT [TITLE=FILE...]
                                                third-party licences of the shipped binaries,
                                                then each FILE (L09C: Linux's statically
                                                linked runtime; an empty TITLE appends FILE
                                                as it is)
  archive STAGE TOPLEVEL OUT                    a deterministic .tar.gz of STAGE/TOPLEVEL
  render TEMPLATE OUT KEY=VALUE...              replace @KEY@ placeholders
  self-contained PREFIX [LIBRARIES]             refuse a Mach-O that names a .bundle (R02K);
                                                with LIBRARIES (L09C), an ELF file needing a
                                                library not listed, or with a search path
  check-version VERSION REFERENCE               (L09C) refuse a bad version or reference
  check-pin PINS NAME FILE                      (L09C) refuse FILE unless its sha256 is NAME's pin
  key-lines TRUST...                            (L09C) one Markdown line per release key
"""
import base64
import gzip
import hashlib
import io
import json
import os
import re
import struct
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


def check_version(version, reference):
    if not VERSION.match(version):
        raise SystemExit(f"version {version!r}: 1-64 of A-Z a-z 0-9 . _ -, starting alphanumeric")
    if not re.match(r"^[^/@]+/[^@]+@sha256:[0-9a-f]{64}$", reference):
        raise SystemExit(f"runtime reference {reference!r} must be REGISTRY/REPOSITORY@sha256:DIGEST")


def trusted_keys(trust_files):
    """The union of the trust files' keys; one key ID naming two keys is refused."""
    keys = {}
    for trust in trust_files:
        loaded = json.load(open(trust))
        if not isinstance(loaded, dict) or not loaded or not all(isinstance(v, str) for v in loaded.values()):
            raise SystemExit(f"trust file {trust}: {{keyId: base64 public key}}")
        for key_id, key in loaded.items():
            if keys.get(key_id, key) != key:
                raise SystemExit(f"trust files disagree about key {key_id}")
            keys[key_id] = key
    return keys


def install_json(prefix, version, reference, *trust_files):
    check_version(version, reference)
    if not trust_files:
        raise SystemExit("install-json needs at least one trust file")
    keys = trusted_keys(trust_files)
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


def notice(root, checkouts, gomodcache, out, *extras):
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
                     "the Go standard library are those linked into koala-net. ")
        if extras:
            handle.write("The Swift runtime,\nFoundation and Dispatch are linked into the Swift binaries; "
                         "their licences, and the\nother programs shipped, follow the Go entries.\n")
        else:
            handle.write("The Swift runtime and\nFoundation are part of macOS and are not shipped.\n")
        for name, version, location, licence in entries:
            handle.write(f"\n{'=' * 78}\n{name} {version}\n{location}\n{'=' * 78}\n\n")
            handle.write(licence.read_text(errors="replace").rstrip() + "\n")
        for extra in extras:
            title, _, path = extra.partition("=")
            text = Path(path).read_text(errors="replace").rstrip() + "\n"
            if title:
                handle.write(f"\n{'=' * 78}\n{title}\n{'=' * 78}\n\n")
            else:
                handle.write("\n")
            handle.write(text)
    os.chmod(out, 0o644)
    print(f"{len(entries)} third-party components, {len(extras)} further notices")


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


ELF = b"\x7fELF"
NAME_BYTES = frozenset(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")


def resource_bundles(data):
    """SwiftPM's Linux resource bundle names, `PACKAGE_TARGET.resources`:
    each `.resources` ending a name, read back to the name's start (a
    linear scan; a regular expression backtracks for minutes over a large
    binary's long symbol names)."""
    found, position = set(), data.find(b".resources")
    while position != -1:
        end = position + len(b".resources")
        if end == len(data) or data[end] not in NAME_BYTES:
            start = position
            while start > 0 and data[start - 1] in NAME_BYTES:
                start -= 1
            if b"_" in data[start:position]:
                found.add(data[start:end])
        position = data.find(b".resources", end)
    return found


def elf_dynamic(data):
    """(needed, search paths) from a 64-bit little-endian ELF file's dynamic
    section: DT_NEEDED, and DT_RPATH and DT_RUNPATH. A static file has none.
    Read through the section headers; a file whose program headers have a
    dynamic segment (what the loader reads) but whose sections do not show
    it is refused, never passed as static."""
    if data[4] != 2 or data[5] != 1:
        raise SystemExit("not a 64-bit little-endian ELF file")
    phoff, shoff = struct.unpack_from("<QQ", data, 0x20)
    phentsize, phnum, shentsize, shnum = struct.unpack_from("<HHHH", data, 0x36)
    loaded_dynamic = any(struct.unpack_from("<I", data, phoff + i * phentsize)[0] == 2 for i in range(phnum))  # PT_DYNAMIC
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
    needed, paths = [], []
    for _, kind, _, _, offset, size, link, _, _, entsize in sections:
        if kind != 6:  # SHT_DYNAMIC
            continue
        strings = sections[link]
        def string(index):
            start = strings[4] + index
            return data[start:data.index(b"\0", start)].decode()
        for position in range(offset, offset + size, entsize or 16):
            tag, value = struct.unpack_from("<qQ", data, position)
            if tag == 0:
                break
            if tag == 1:
                needed.append(string(value))
            elif tag in (15, 29):
                paths.append(string(value))
    if loaded_dynamic and not any(section[1] == 6 for section in sections):
        raise SystemExit("an ELF file with a dynamic segment but no dynamic section cannot be checked")
    return needed, paths


def self_contained(prefix, libraries=None):
    """R02K: a SwiftPM resource accessor names its bundle, and on another Mac
    neither the bundle nor the build path it falls back to exists (a
    fatalError). Shipped binaries must name no bundle at all."""
    if libraries is not None:
        return self_contained_elf(prefix, json.load(open(libraries)))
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


def self_contained_elf(prefix, allowed):
    """L09C: the Linux R02K. Every ELF file needs only the system libraries
    LIBRARIES lists ({soname: Ubuntu package}), has no search path but
    SwiftPM's `$ORIGIN` (the binary's own directory, the private install
    directory once installed; any other could be a build directory), and
    names no SwiftPM resource bundle (`PACKAGE_TARGET.resources`, beside the
    build's executable only)."""
    found, scanned, packages = [], 0, set()
    for path in sorted(Path(prefix).rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with open(path, "rb") as handle:
            if handle.read(4) != ELF:
                continue
            handle.seek(0)
            data = handle.read()
        scanned += 1
        relative = path.relative_to(prefix)
        needed, paths = elf_dynamic(data)
        for library in needed:
            if library in allowed:
                packages.add(allowed[library])
            else:
                found.append(f"{relative}: needs {library}, which the release does not list")
        found += [f"{relative}: library search path {p}" for p in paths if p != "$ORIGIN"]
        found += [f"{relative}: names {m.decode()}" for m in sorted(resource_bundles(data))]
    if found:
        raise SystemExit("binaries that cannot run on another Linux machine as built:\n  " + "\n  ".join(found))
    print(f"{scanned} ELF files need only listed system libraries ({', '.join(sorted(packages)) or 'none'})")


def check_pin(pins, name, path):
    pin = json.load(open(pins))[name]
    observed = sha256(path)
    if observed != pin["sha256"]:
        raise SystemExit(f"{name}: {path} has sha256 {observed}; {pins} pins {pin['sha256']} ({pin['version']})")
    print(f"{name} {pin['version']}: sha256 {observed}, as pinned")


def key_lines(*trust_files):
    for key_id, key in sorted(trusted_keys(trust_files).items()):
        print(f"  - `{key_id}`, public key sha256 `{hashlib.sha256(base64.b64decode(key)).hexdigest()}`")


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
    elif command == "check-version": check_version(*arguments)
    elif command == "check-pin": check_pin(*arguments)
    elif command == "key-lines": key_lines(*arguments)
    else: raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
