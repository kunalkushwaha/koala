#!/usr/bin/env python3
"""Validate F10 schemas, fixtures, OpenAPI surface, and SQLite invariants."""

from __future__ import annotations

import hashlib
import json
import re
import sqlite3
import sys
from copy import deepcopy
from pathlib import Path

from jsonschema import FormatChecker
from jsonschema.validators import validator_for
from openapi_spec_validator import validate as validate_openapi
from referencing import Registry, Resource


class DuplicateKey(ValueError):
    def __init__(self, key: str):
        super().__init__(f"duplicate JSON key: {key}")
        self.key = key


def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise DuplicateKey(key)
        result[key] = value
    return result


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=no_duplicates)


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition:
            raise AssertionError(message)

    def rejects(self, operation, message: str):
        self.count += 1
        try:
            operation()
        except (sqlite3.IntegrityError, sqlite3.OperationalError):
            return
        raise AssertionError(message)


def schema_registry(schema_dir: Path):
    schemas = [load(path) for path in sorted(schema_dir.glob("*.json"))]
    registry = Registry().with_resources(
        [(item["$id"], Resource.from_contents(item)) for item in schemas]
    )
    by_id = {item["$id"]: item for item in schemas}
    return schemas, registry, by_id


def resolve_schema(reference: str, by_id: dict):
    base, _, fragment = reference.partition("#")
    node = by_id[base]
    if fragment:
        for part in fragment.lstrip("/").split("/"):
            node = node[part.replace("~1", "/").replace("~0", "~")]
    return node


def error_pointer(error) -> str:
    parts = [str(part) for part in error.absolute_path]
    match = re.search(r"'([^']+)' was unexpected", error.message)
    if match:
        parts.append(match.group(1))
    return "/" + "/".join(parts) if parts else "/"


def nested_errors(errors):
    for error in errors:
        yield error
        yield from nested_errors(error.context)


def validate_fixtures(root: Path, registry: Registry, by_id: dict, checks: Checks):
    valid = sorted((root / "fixtures").glob("*/valid/*.json"))
    valid += sorted((root / "fixtures/manifests/valid").glob("*.json"))
    for path in valid:
        fixture = load(path)
        schema = resolve_schema(fixture["schema"], by_id)
        cls = validator_for(schema)
        cls(schema, registry=registry, format_checker=FormatChecker()).validate(fixture["instance"])
        checks.require(True, f"valid fixture rejected: {path}")

    invalid = sorted((root / "fixtures").glob("*/invalid/*.json"))
    invalid += sorted((root / "fixtures/manifests/invalid").glob("*.json"))
    seen = set()
    for path in invalid:
        if path in seen:
            continue
        seen.add(path)
        if path.name == "duplicate-key.json":
            try:
                load(path)
            except DuplicateKey as error:
                checks.require(error.key == "kind", "wrong duplicate key reported")
                continue
            raise AssertionError("duplicate-key fixture parsed successfully")
        fixture = load(path)
        if "semantic" in fixture:
            actual = fixture["instance"]["protocol"]["major"]
            checks.require(actual != fixture["semantic"]["requiredMajor"],
                           f"semantic invalid fixture accepted: {path}")
            continue
        schema = resolve_schema(fixture["schema"], by_id)
        cls = validator_for(schema)
        errors = sorted(
            cls(schema, registry=registry, format_checker=FormatChecker())
            .iter_errors(fixture["instance"]), key=lambda error: list(error.path)
        )
        checks.require(bool(errors), f"invalid fixture accepted: {path}")
        pointers = [error_pointer(error) for error in nested_errors(errors)]
        expected = fixture["expectedPointer"]
        checks.require(any(pointer == expected or pointer.startswith(expected + "/")
                           or expected.startswith(pointer + "/") for pointer in pointers),
                       f"{path}: expected pointer {expected}, got {pointers}")

    guest_schema = resolve_schema(
        "https://koala.dev/contracts/v1/guest-control.schema.json#/$defs/Envelope", by_id)
    guest_validator = validator_for(guest_schema)(guest_schema, registry=registry)
    for profile in ("lean", "full"):
        rows = [json.loads(line, object_pairs_hook=no_duplicates) for line in
                (root / f"fixtures/guest/{profile}/transcript.jsonl")
                .read_text(encoding="utf-8").splitlines()]
        checks.require(len(rows) == 3, f"{profile} transcript shape changed")
        checks.require(all(not list(guest_validator.iter_errors(row)) for row in rows),
                       f"{profile} transcript failed guest schema")
        checks.require(rows[0]["body"]["protocol"]["major"] == 1,
                       f"{profile} transcript conflates upstream protocol")


def json_blocks(path: Path):
    text = path.read_text(encoding="utf-8")
    return [json.loads(block, object_pairs_hook=no_duplicates) for block in
            re.findall(r"```json\n(.*?)\n```", text, flags=re.DOTALL)]


def validate_documentation_examples(repo: Path, registry: Registry, by_id: dict,
                                    checks: Checks):
    config_blocks = json_blocks(repo / "docs/configuration.md")
    vm_file = next(block for block in config_blocks if block.get("kind") == "VirtualMachine")
    daemon = next(block for block in config_blocks
                  if block.get("kind") == "DaemonConfiguration")
    vm_schema = resolve_schema(
        "https://koala.dev/contracts/v1/configuration.schema.json#/$defs/VMFile", by_id)
    daemon_schema = resolve_schema(
        "https://koala.dev/contracts/v1/configuration.schema.json#/$defs/DaemonConfiguration",
        by_id)
    validator_for(vm_schema)(vm_schema, registry=registry).validate(vm_file)
    validator_for(daemon_schema)(daemon_schema, registry=registry).validate(daemon)
    checks.require(vm_file == load(repo / "docs/contracts/fixtures/configuration/valid/vm.json")
                   ["instance"], "configuration VM example drifted from its fixture")
    checks.require(daemon == load(
        repo / "docs/contracts/fixtures/configuration/valid/daemon.json")["instance"],
        "daemon example drifted from its fixture")
    api_vm = next(block for block in json_blocks(repo / "docs/api.md")
                  if {"name", "mode", "profile", "image", "resources"} <= set(block))
    spec_schema = resolve_schema(
        "https://koala.dev/contracts/v1/vm-spec.schema.json#/$defs/VMSpec", by_id)
    validator_for(spec_schema)(spec_schema, registry=registry).validate(api_vm)
    checks.require(True, "API VM example failed its schema")

    guest_types = set(by_id["https://koala.dev/contracts/v1/guest-control.schema.json"]
                      ["$defs"]["Envelope"]["properties"]["type"]["enum"])
    host_requests = {
        "Prepare", "ExecStart", "ExecQuery", "ExecInputEOF", "ExecResize",
        "ExecSignal", "TransferOpen", "TransferCommit", "TransferCancel",
        "CollectStats", "Shutdown", "Ping",
    }
    checks.require(host_requests <= guest_types,
                   "guest operation table is not represented in the schema")


def validate_api(repo: Path, contracts: Path, checks: Checks):
    openapi_path = contracts / "openapi.json"
    document = load(openapi_path)
    structural = deepcopy(document)
    stack = [structural]
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            if isinstance(node.get("$ref"), str) and node["$ref"].startswith("schemas/"):
                node.clear()
                node["type"] = "object"
            else:
                stack.extend(node.values())
        elif isinstance(node, list):
            stack.extend(node)
    validate_openapi(structural)
    checks.require(document["openapi"] == "3.1.0", "OpenAPI version changed")
    checks.require(document["x-koala-transport"] == {
        "kind": "unix-domain-socket", "tcpListener": False},
        "public transport is not the private Unix socket")
    semantic = {}
    pattern = re.compile(r"^\| `(GET|POST|PUT|DELETE) ([^`]+)` \|")
    for line in (repo / "docs/api.md").read_text(encoding="utf-8").splitlines():
        match = pattern.match(line)
        if match:
            semantic.setdefault(match.group(2), set()).add(match.group(1).lower())
    actual = {
        path: {key for key in item if key in {"get", "post", "put", "delete"}}
        for path, item in document["paths"].items()
    }
    checks.require(actual == semantic, "OpenAPI endpoint/method surface differs from api.md")
    checks.require(not any(any(word in path.lower() for word in
                                   ("snapshot", "clone", "gpu", "peer", "network-policy"))
                               for path in actual), "deferred endpoint leaked into v1")

    def parameter(operation, name):
        for item in operation.get("parameters", []):
            if "$ref" in item:
                item = document["components"]["parameters"][item["$ref"].split("/")[-1]]
            if item.get("name") == name:
                return item
        return None

    for path in ("/v1/vms/{id}/spec", "/v1/vms/{id}/runtime-updates"):
        method = "put" if path.endswith("spec") else "post"
        checks.require(parameter(document["paths"][path][method], "If-Match")["required"],
                       f"If-Match must be required on {path}")
    for path, method in (("/v1/vms/{id}/start", "post"),
                         ("/v1/vms/{id}/stop", "post"),
                         ("/v1/vms/{id}", "delete")):
        checks.require(parameter(document["paths"][path][method], "If-Match")["required"] is False,
                       f"If-Match must be optional on {path}")
    for path, method in (("/v1/credential-uploads/{id}", "put"),
                         ("/v1/secrets/{name}", "post")):
        operation = document["paths"][path][method]
        checks.require(parameter(operation, "Idempotency-Key") is None,
                       f"binary upload accepts Idempotency-Key: {path}")
        checks.require("application/octet-stream" in operation["requestBody"]["content"],
                       f"binary upload media type changed: {path}")
    job = document["paths"]["/v1/jobs"]["post"]
    checks.require(job["responses"]["202"]["content"]["application/json"]["schema"] ==
                   {"$ref": "#/components/schemas/JobReceipt"},
                   "job acceptance response is not the durable receipt")
    job_result = load(contracts / "schemas/public-api.schema.json")["$defs"][
        "JobOperationResult"]
    checks.require(set(job_result["required"]) == {
        "schemaVersion", "vmId", "runId", "executionId", "vmState",
        "executionState", "executionReason", "cleanupState", "infrastructureState",
    }, "job operation result can omit an authority field")


def validate_database(sql_path: Path, checks: Checks):
    connection = sqlite3.connect(":memory:")
    connection.executescript(sql_path.read_text(encoding="utf-8"))
    checks.require(connection.execute("PRAGMA foreign_keys").fetchone()[0] == 1,
                   "foreign keys are disabled")
    checks.require(connection.execute("PRAGMA user_version").fetchone()[0] == 1,
                   "database schema version changed")
    now = "2026-10-02T00:00:00Z"
    connection.execute("BEGIN")
    connection.execute("INSERT INTO vms VALUES (?,?,?,?,?,?,?,?)",
                       ("vm1", "build", "job", 1, "Stopped", "remove", now, None))
    connection.execute("INSERT INTO vm_specs VALUES (?,?,?,?,?,?,?)",
                       ("vm1", 1, "{}", "sha256:image", "sha256:runtime", "lean", now))
    connection.commit()
    checks.require(True, "deferred VM/spec insertion failed")
    checks.rejects(lambda: connection.execute("INSERT INTO vms VALUES (?,?,?,?,?,?,?,?)",
                   ("vm2", "build", "job", 1, "Stopped", "remove", now, None)),
                   "active VM name reuse was accepted")
    connection.rollback()
    connection.execute("UPDATE vms SET deleted_at=? WHERE id='vm1'", (now,))
    connection.commit()
    connection.execute("BEGIN")
    connection.execute("INSERT INTO vms VALUES (?,?,?,?,?,?,?,?)",
                       ("vm2", "build", "job", 1, "Stopped", "remove", now, None))
    connection.execute("INSERT INTO vm_specs VALUES (?,?,?,?,?,?,?)",
                       ("vm2", 1, "{}", "sha256:image", "sha256:runtime", "lean", now))
    connection.commit()
    checks.require(True, "deleted VM name could not be reused")
    connection.execute("INSERT INTO disks VALUES (?,?,?,?,?,?,?,?)",
                       ("disk1", "volume", "cache", None, "d1", None, 4096, "ready"))
    connection.commit()
    checks.rejects(lambda: connection.execute("INSERT INTO disks VALUES (?,?,?,?,?,?,?,?)",
                   ("disk2", "volume", "cache", None, "d2", None, 4096, "ready")),
                   "active volume name reuse was accepted")
    connection.rollback()
    connection.execute("UPDATE disks SET state='deleted' WHERE id='disk1'")
    connection.execute("INSERT INTO disks VALUES (?,?,?,?,?,?,?,?)",
                       ("disk2", "volume", "cache", None, "d2", None, 4096, "ready"))
    connection.commit()
    checks.require(True, "deleted volume name could not be reused")
    checks.rejects(lambda: connection.execute(
        "INSERT INTO reservations(id,kind,bytes) VALUES ('orphan','preparation',1)"),
        "orphan reservation was accepted")
    connection.rollback()
    connection.execute("INSERT INTO operations VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                       ("op1", "vm2", None, "prepare", "running", "intent", 0,
                        None, None, now, None))
    connection.commit()
    checks.rejects(lambda: connection.execute(
        "INSERT INTO reservations VALUES (?,?,?,?,?,?,?)",
        ("mismatch", "vm1", None, "op1", "preparation", 1, None)),
        "reservation VM mismatch was accepted")
    connection.rollback()
    connection.execute("INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                       ("run1", "vm2", 1, 1, "worker1", 1, "start1", now,
                        None, None, 0))
    connection.commit()
    checks.rejects(lambda: connection.execute("INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                   ("run2", "vm2", 1, 1, "worker2", 2, "start2", now,
                    None, None, 0)), "second unterminated run was accepted")
    connection.rollback()
    connection.execute("INSERT INTO executions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                       ("exec1", "vm2", "run1", "op1", "primary", "running", None,
                        None, None, None, now, None, 0, 0))
    connection.commit()
    checks.rejects(lambda: connection.execute(
        "UPDATE executions SET state='completed', reason='timed_out', finished_at=? WHERE id='exec1'",
        (now,)), "invalid completed execution reason was accepted")
    connection.rollback()
    connection.execute("INSERT INTO worker_events VALUES (?,?,?,?,?)",
                       ("run1", 1, "ready", "{}", now))
    connection.commit()
    checks.rejects(lambda: connection.execute("INSERT INTO worker_events VALUES (?,?,?,?,?)",
                   ("run1", 1, "again", "{}", now)), "duplicate journal sequence accepted")
    connection.rollback()
    connection.execute("INSERT INTO leases VALUES (?,?,?,?,?,?,?)",
                       ("lease1", "disk2", "run1", None, "worker1", now, None))
    connection.commit()
    checks.rejects(lambda: connection.execute("INSERT INTO leases VALUES (?,?,?,?,?,?,?)",
                   ("lease2", "disk2", None, "op1", "worker1", now, None)),
                   "second live disk lease was accepted")
    connection.rollback()
    checks.require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                   "SQLite integrity check failed")
    checks.require(connection.execute("PRAGMA foreign_key_check").fetchall() == [],
                   "SQLite foreign-key check failed")


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_f10.py <evidence-directory>", file=sys.stderr)
        return 2
    repo = Path(__file__).resolve().parent.parent
    contracts = repo / "docs/contracts"
    evidence = Path(sys.argv[1]).resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    checks = Checks()
    try:
        schemas, registry, by_id = schema_registry(contracts / "schemas")
        for item in schemas:
            validator_for(item).check_schema(item)
            checks.require(True, f"invalid schema: {item['$id']}")
        validate_fixtures(contracts, registry, by_id, checks)
        validate_documentation_examples(repo, registry, by_id, checks)
        validate_api(repo, contracts, checks)
        validate_database(contracts / "state.sql", checks)
        runtime_full = load(contracts / "fixtures/manifests/valid/runtime-full.json")["instance"]
        catalog_full = load(contracts / "fixtures/manifests/valid/catalog-full.json")["instance"]
        worker = load(contracts / "fixtures/worker/valid/bootstrap.json")["instance"]
        checks.require("guestProtocolMajor" not in runtime_full
                       and runtime_full["koalaGuestProtocol"]["minimum"]["major"] == 1
                       and runtime_full["upstreamAdapter"]["service"] ==
                       "com.apple.containerization.sandbox.v3",
                       "logical and upstream guest protocols are conflated")
        checks.require(runtime_full["koalaGuestProtocol"]["transcriptSHA256"] !=
                       runtime_full["upstreamAdapter"]["evidenceSHA256"],
                       "logical transcript and upstream adapter evidence are conflated")
        checks.require(catalog_full["resources"] == {
            "vcpus": 2, "memoryMiB": 1024, "diskMiB": 8192, "measured": True,
            "status": "selected-default"},
            "full profile measured defaults changed")
        catalog_lean = load(
            contracts / "fixtures/manifests/valid/catalog-lean.json")["instance"]
        checks.require(catalog_lean["resources"] == {
            "vcpus": 1, "memoryMiB": 256, "diskMiB": 1024, "measured": True,
            "status": "selected-default"},
            "F11 lean measured defaults changed")
        performance = load(contracts / "performance-budgets.json")
        checks.require(performance["schemaVersion"] == 1
                       and performance["releaseAcceptance"]["owner"] == "R03"
                       and performance["admission"]["memory"]["balloonCreditAllowed"] is False,
                       "performance budget contract changed")
        checks.require(worker["sandbox"]["mechanism"] == "seatbelt-per-run"
                       and {"packet-socket", "network-lifecycle", "auth-secret"}
                       <= set(worker["descriptors"]), "F09 worker topology missing")
        manifest = load(contracts / "generated/contract-manifest.json")
        checks.require(manifest["generatorVersion"] == 6
                       and any(item["path"] == "performance-budgets.json"
                               for item in manifest["files"]),
                       "F11 budget contract is absent from generator version 6")
        checks.require(len(manifest["files"]) >= 33, "contract manifest is incomplete")
        report = {
            "schemaVersion": 1,
            "status": "ok",
            "checks": checks.count,
            "schemaCount": len(schemas),
            "fixtureCount": len(list((contracts / "fixtures").rglob("*.json"))) + 2,
            "endpointCount": sum(len(methods) for methods in
                                 ({key for key in item if key in {"get","post","put","delete"}}
                                  for item in load(contracts / "openapi.json")["paths"].values())),
            "contractManifestSHA256": hashlib.sha256(
                (contracts / "generated/contract-manifest.json").read_bytes()).hexdigest(),
            "sqliteVersion": sqlite3.sqlite_version,
        }
        (evidence / "report.json").write_text(
            json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        (evidence / "tool-versions.txt").write_text(
            f"python={sys.version.split()[0]}\nsqlite={sqlite3.sqlite_version}\n",
            encoding="utf-8")
    except Exception as error:
        print(f"F10 validation failed: {error}", file=sys.stderr)
        return 1
    print(f"F10 validation passed: {checks.count} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
