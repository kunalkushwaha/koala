#!/usr/bin/env python3
"""L09C: the licences of a Rust program and every crate it links, for the
Linux release's NOTICE. Run in the pinned Rust image with the program's
source checked out at its pinned commit:

  cargo_licences.py SOURCE PACKAGE TARGET OUT

Writes OUT: PACKAGE's own licence files (its crate's, its repository's and
its LICENSES/ directory's), then each crate reachable from
PACKAGE through normal (linked) dependencies on TARGET, in name order, with
its version, declared licence and the licence files in its source. A text
that appeared before is named, not repeated. A crate with no licence file is
listed with its declared licence and the words "no licence file".
"""
import hashlib
import json
import subprocess
import sys
from pathlib import Path

NAMES = ("LICENSE", "LICENCE", "COPYING", "NOTICE", "UNLICENSE", "COPYRIGHT")


def licence_files(directory):
    found = []
    for path in sorted(Path(directory).iterdir()):
        upper = path.name.upper()
        if path.is_file() and any(upper.startswith(name) for name in NAMES):
            found.append(path)
    return found


def main():
    source, package, target, out = sys.argv[1:5]
    metadata = json.loads(subprocess.run(
        ["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", target],
        cwd=source, capture_output=True, text=True, check=True).stdout)
    packages = {p["id"]: p for p in metadata["packages"]}
    nodes = {n["id"]: n for n in metadata["resolve"]["nodes"]}
    root = next(p["id"] for p in metadata["packages"] if p["name"] == package and p["source"] is None)
    seen, stack = set(), [root]
    while stack:
        current = stack.pop()
        if current in seen:
            continue
        seen.add(current)
        for dependency in nodes[current]["deps"]:
            if any(kind["kind"] is None for kind in dependency["dep_kinds"]):
                stack.append(dependency["pkg"])
    texts = {}
    order = [root] + sorted((p for p in seen if p != root), key=lambda p: (packages[p]["name"], packages[p]["version"]))
    with open(out, "w") as handle:
        for identifier in order:
            item = packages[identifier]
            directory = Path(item["manifest_path"]).parent
            local = item["source"] is None
            if local and identifier != root:
                continue  # the program's own workspace crates: its licence, above
            handle.write(f"\n{'-' * 78}\n{item['name']} {item['version']}"
                         f" ({item.get('license') or 'no declared licence'})\n")
            if item.get("repository"):
                handle.write(f"{item['repository']}\n")
            files = licence_files(directory)
            if identifier == root:  # the repository's own (cloud-hypervisor keeps them in LICENSES/)
                files += [f for f in licence_files(source) if f not in files]
                if (Path(source) / "LICENSES").is_dir():
                    files += sorted(f for f in (Path(source) / "LICENSES").iterdir() if f.is_file())
            if not files:
                handle.write("no licence file in the crate; its declared licence is above\n")
            for path in files:
                text = path.read_text(errors="replace").rstrip() + "\n"
                digest = hashlib.sha256(text.encode()).hexdigest()
                if digest in texts:
                    handle.write(f"{path.name}: the same text as {texts[digest]}\n")
                    continue
                texts[digest] = f"{item['name']} {item['version']} {path.name}"
                handle.write(f"{'-' * 78}\n{path.name}:\n\n{text}")
    crates = sum(1 for p in order if packages[p]["source"] is not None)
    print(f"{package}: {crates} crates, {len(texts)} distinct licence texts")


if __name__ == "__main__":
    main()
