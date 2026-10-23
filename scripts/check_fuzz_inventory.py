#!/usr/bin/env python3
"""S02A1: check fuzz/inventory.json against the code.

Fails when a production file uses a decoding primitive but is neither an
inventory entry's file nor listed in notBoundary; when an entry names a target
that does not exist or has no target and no justification; or when a Swift
fuzz target is missing from the inventory or has no seeds.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SWIFT_PRIMITIVES = re.compile(r"StrictJSONDocument\.parse|StrictJSON\.canonicalObject|JSONDecoder\(\)|BoundedJSON\.object|BrokerJSON\.object|"
                              r"JSONSerialization\.jsonObject|readFrame\(|CanonicalJSON\.")
GO_PRIMITIVES = re.compile(r"json\.Unmarshal|json\.NewDecoder")
REQUIRED = ("id", "source", "file", "symbol", "decodes", "kind", "limits", "expected", "target")
SOURCES = {"guest", "api", "registry", "worker", "network-helper", "shared"}
KINDS = {"pure", "stateful", "io"}


def decoder_files():
    found = set()
    for path in (ROOT / "Sources").rglob("*.swift"):
        if "Fixture" not in str(path.relative_to(ROOT)) and SWIFT_PRIMITIVES.search(path.read_text()):
            found.add(str(path.relative_to(ROOT)))
    for path in (ROOT / "NetworkHelper").rglob("*.go"):
        if not path.name.endswith("_test.go") and GO_PRIMITIVES.search(path.read_text()):
            found.add(str(path.relative_to(ROOT)))
    return found


def swift_targets():
    text = (ROOT / "Tests/KoalaFuzzTests/FuzzTargets.swift").read_text()
    body = text.split("static let all", 1)[1].split("static let selfTests", 1)[0]
    return set(re.findall(r'^\s*"([a-z0-9-]+)":', body, re.M))


def target_exists(target, swift):
    if target in swift:
        return True
    if target.startswith("go:"):
        package, function = target[3:].split(".", 1)
        return any(re.search(rf"func {function}\(", p.read_text())
                   for p in (ROOT / "NetworkHelper/internal" / package).glob("*_test.go"))
    if target.startswith("c:"):
        return (ROOT / "fuzz/corpus" / target[2:]).is_dir() and (ROOT / "scripts/fuzz_c_transfer.py").exists()
    return False


def main():
    inventory = json.loads((ROOT / "fuzz/inventory.json").read_text())
    entries, not_boundary = inventory["entries"], inventory["notBoundary"]
    swift = swift_targets()
    problems = []
    ids = [entry.get("id") for entry in entries]
    problems += [f"duplicate id {i}" for i in sorted({i for i in ids if ids.count(i) > 1})]
    for entry in entries:
        name = entry.get("id", "?")
        problems += [f"{name}: missing {field}" for field in REQUIRED if not entry.get(field)]
        if entry.get("source") not in SOURCES:
            problems.append(f"{name}: unknown source {entry.get('source')}")
        if entry.get("kind") not in KINDS:
            problems.append(f"{name}: unknown kind {entry.get('kind')}")
        if not (ROOT / entry.get("file", "")).exists():
            problems.append(f"{name}: {entry.get('file')} does not exist")
        target = entry.get("target", "")
        if target == "none" or entry.get("justification"):
            if not entry.get("justification"):
                problems.append(f"{name}: no target and no justification")
        if target != "none" and not target_exists(target, swift):
            problems.append(f"{name}: target {target} does not exist")
        if entry.get("kind") in ("pure", "stateful") and target == "none":
            problems.append(f"{name}: a {entry['kind']} decoder needs a fuzz target")
    covered = {entry["file"] for entry in entries} | set(not_boundary)
    for path in sorted(decoder_files() - covered):
        problems.append(f"{path}: uses a decoding primitive but is not in the inventory or notBoundary")
    for path, reason in not_boundary.items():
        if not reason:
            problems.append(f"{path}: notBoundary needs a reason")
        if not (ROOT / path).exists():
            problems.append(f"{path}: notBoundary file does not exist")
    # S02A2: untrusted JSON read with Foundation's recursive parser must go
    # through BoundedJSON; every raw call in a boundary file needs a reason.
    allowed = inventory.get("rawJSONSerialization", [])
    for path in sorted({entry["file"] for entry in entries if entry["file"].endswith(".swift")}):
        for number, line in enumerate((ROOT / path).read_text().split("\n"), 1):
            if "JSONSerialization.jsonObject" in line and not any(
                    a["file"] == path and a["contains"] in line and a.get("reason") for a in allowed):
                problems.append(f"{path}:{number}: raw JSONSerialization.jsonObject on a trust boundary; use BoundedJSON")
    for a in allowed:
        if not any(a["contains"] in line for line in (ROOT / a["file"]).read_text().split("\n")):
            problems.append(f"{a['file']}: the rawJSONSerialization allowance '{a['contains']}' matches nothing")
    named = {entry["target"] for entry in entries}
    for target in sorted(swift - named):
        problems.append(f"Swift target {target} is not named by any inventory entry")
    for target in sorted(swift):
        directory = ROOT / "fuzz/corpus" / target
        if not directory.is_dir() or not any(directory.iterdir()):
            problems.append(f"Swift target {target} has no seeds in fuzz/corpus")
    if problems:
        print("\n".join(problems))
        sys.exit(f"fuzz inventory: {len(problems)} problem(s)")
    print(f"fuzz inventory: {len(entries)} entries, {len(swift)} Swift targets, "
          f"{len(decoder_files())} decoder files covered")


if __name__ == "__main__":
    main()
