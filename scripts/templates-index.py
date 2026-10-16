#!/usr/bin/env python3
"""W15: build the template tree that a release publishes to the Homebrew tap.

  templates-index.py OUT --serial N [--repo DIR]

Writes OUT/templates/vm/NAME.json (from examples/NAME/template.json),
OUT/templates/policy/NAME.json (from Configuration/broker-templates/NAME.json),
and OUT/templates/index.json: canonical JSON (sorted keys, no spaces) with
each file's kind, name, version, path and sha256. Each file is copied byte
for byte. OUT/templates must not exist.

Then sign the index with the release key:
  koala-runtime sign --key-id ID --input OUT/templates/index.json \\
    --output OUT/templates/index.json.sig

The serial must be higher than the published one's: koala refuses an index
older than the one it has."""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

NAME = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
MAXIMUM_FILE = 65536
MAXIMUM_ENTRIES = 128


def template(path, kind, name):
    data = path.read_bytes()
    label = str(path)
    if len(data) > MAXIMUM_FILE:
        raise SystemExit(f"{label}: larger than {MAXIMUM_FILE} bytes")
    if not NAME.fullmatch(name):
        raise SystemExit(f"{label}: {name!r} is not a template name")
    document = json.loads(data)
    if not isinstance(document, dict) or document.get("name") != name:
        raise SystemExit(f"{label}: its \"name\" must be {name!r}")
    version = document.get("version")
    if type(version) is not int or not 1 <= version <= 10000:
        raise SystemExit(f"{label}: its \"version\" must be an integer from 1 to 10000")
    return {"kind": kind, "name": name, "version": version, "path": f"templates/{kind}/{name}.json",
            "sha256": hashlib.sha256(data).hexdigest()}, data


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("out", type=Path)
    parser.add_argument("--serial", type=int, required=True)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    arguments = parser.parse_args()
    if not 1 <= arguments.serial <= 2**31 - 1:
        raise SystemExit("--serial is from 1 to 2147483647")
    tree = arguments.out / "templates"
    if tree.exists():
        raise SystemExit(f"refusing: {tree} exists")

    sources = [("vm", path, path.parent.name) for path in sorted((arguments.repo / "examples").glob("*/template.json"))]
    sources += [("policy", path, path.stem)
                for path in sorted((arguments.repo / "Configuration/broker-templates").glob("*.json"))]
    entries = [template(path, kind, name) for kind, path, name in sources]
    if not entries or len(entries) > MAXIMUM_ENTRIES:
        raise SystemExit(f"expected 1 to {MAXIMUM_ENTRIES} templates, found {len(entries)}")
    entries.sort(key=lambda item: (item[0]["kind"], item[0]["name"]))

    for kind in ("vm", "policy"):
        (tree / kind).mkdir(parents=True)
    for entry, data in entries:
        (arguments.out / entry["path"]).write_bytes(data)
    index = {"schemaVersion": 1, "serial": arguments.serial, "templates": [entry for entry, _ in entries]}
    (tree / "index.json").write_bytes(
        json.dumps(index, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode())
    for entry, _ in entries:
        print(f"{entry['kind']} {entry['name']} v{entry['version']}")
    print(f"wrote {tree / 'index.json'} (serial {arguments.serial}, {len(entries)} templates)")


if __name__ == "__main__":
    sys.exit(main())
