#!/usr/bin/env python3
"""Canonicalize authored F10 contracts and generate their digest manifest."""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

GENERATOR_VERSION = 5


class DuplicateKey(ValueError):
    pass


def pairs_no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise DuplicateKey(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=pairs_no_duplicates)


def canonical_json(value) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=True, separators=(",", ": ")) + "\n").encode()


def canonical_jsonl(path: Path) -> bytes:
    rows = []
    for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            value = json.loads(line, object_pairs_hook=pairs_no_duplicates)
        except ValueError as error:
            raise ValueError(f"{path}:{line_number}: {error}") from error
        rows.append(json.dumps(value, sort_keys=True, separators=(",", ":")))
    return ("\n".join(rows) + "\n").encode()


def authored_files(root: Path) -> list[Path]:
    files = [root / "openapi.json", root / "performance-budgets.json"]
    files += sorted(root.glob("state*.sql"))
    files += sorted((root / "schemas").glob("*.json"))
    files += sorted(path for path in (root / "fixtures").rglob("*") if path.is_file())
    return files


def validate_references(root: Path) -> None:
    schemas = [load_json(path) for path in sorted((root / "schemas").glob("*.json"))]
    ids = {schema["$id"] for schema in schemas}
    if len(ids) != len(schemas):
        raise ValueError("schema $id values must be unique")
    known = ids | {str((root / "openapi.json").resolve())}
    for path in [root / "openapi.json", *sorted((root / "schemas").glob("*.json"))]:
        value = load_json(path)
        stack = [value]
        while stack:
            node = stack.pop()
            if isinstance(node, dict):
                ref = node.get("$ref")
                if isinstance(ref, str) and not ref.startswith(("#", "schemas/")):
                    base = ref.split("#", 1)[0]
                    if base not in known:
                        raise ValueError(f"unresolved $ref in {path}: {ref}")
                stack.extend(node.values())
            elif isinstance(node, list):
                stack.extend(node)


def build_manifest(root: Path) -> dict:
    records = []
    for path in authored_files(root):
        data = path.read_bytes()
        records.append({
            "path": str(path.relative_to(root)),
            "sha256": hashlib.sha256(data).hexdigest(),
            "sizeBytes": len(data),
        })
    return {"schemaVersion": 1, "generatorVersion": GENERATOR_VERSION, "files": records}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.write == args.check:
        parser.error("choose exactly one of --write or --check")
    root = Path(__file__).resolve().parent.parent / "docs" / "contracts"
    changed = []
    for path in authored_files(root):
        if path.name == "duplicate-key.json":
            continue
        if path.suffix == ".json":
            expected = canonical_json(load_json(path))
        elif path.suffix == ".jsonl":
            expected = canonical_jsonl(path)
        else:
            continue
        if path.read_bytes() != expected:
            if args.write:
                path.write_bytes(expected)
            else:
                changed.append(str(path.relative_to(root)))
    validate_references(root)
    generated = root / "generated"
    generated.mkdir(exist_ok=True)
    manifest_path = generated / "contract-manifest.json"
    expected_manifest = canonical_json(build_manifest(root))
    if args.write:
        manifest_path.write_bytes(expected_manifest)
    elif not manifest_path.is_file() or manifest_path.read_bytes() != expected_manifest:
        changed.append(str(manifest_path.relative_to(root)))
    if changed:
        print("non-canonical or stale: " + ", ".join(changed), file=sys.stderr)
        return 1
    print(f"F10 contracts canonical: {len(authored_files(root))} authored files")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
