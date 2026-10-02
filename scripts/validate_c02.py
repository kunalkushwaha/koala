#!/usr/bin/env python3
"""Independently validate C02 Unix API and durable-operation evidence."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import sys
from pathlib import Path


class Checks:
    def __init__(self): self.count = 0
    def require(self, condition: bool, message: str):
        self.count += 1
        if not condition: raise AssertionError(message)


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def status(evidence: Path, name: str) -> int:
    return int((evidence / f"{name}.status").read_text().strip())


def error_code(evidence: Path, name: str) -> str:
    return load(evidence / f"{name}.json")["error"]["code"]


def scalar(database: Path, sql: str):
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try: return connection.execute(sql).fetchone()[0]
    finally: connection.close()


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_c02.py EVIDENCE", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    checks = Checks()

    system = load(evidence / "system.json")
    checks.require(status(evidence, "system") == 200, "system endpoint failed")
    checks.require(system["apiVersion"] == "v1" and system["architecture"] == "arm64",
                   "system identity wrong")
    checks.require(system["serverBuild"] == "c02-fixture", "server build missing")
    checks.require(system["runtimeBundleVersions"] == {}, "runtime versions not explicit")
    checks.require(system["admission"] == {
        "acceptingNewVMs": False, "pressure": "unavailable"},
        "admission availability wrong")
    checks.require(all(system["capabilities"][key] is False for key in (
        "snapshots", "cloning", "gpuDelegation", "peerVMGrants",
        "livePolicyReplacement")), "deferred capability advertised")
    checks.require(system["budgets"]["maximumControlBodyBytes"] == 1024 * 1024
                   and system["budgets"]["maximumHeaderBytes"] == 64 * 1024,
                   "protocol budgets wrong")

    metadata = load(evidence / "socket-metadata.json")
    checks.require(metadata["directoryMode"] == "0o700", "runtime directory mode")
    checks.require(metadata["socketMode"] == "0o600", "socket mode")
    checks.require(metadata["directoryUID"] == os.geteuid()
                   and metadata["socketUID"] == os.geteuid(), "socket owner")
    checks.require(metadata["socketIsSocket"] is True, "socket path is not a socket")
    checks.require(not (evidence / "tcp-listeners.txt").read_text().strip(),
                   "fixture opened a TCP listener")
    checks.require("koala.sock" in (evidence / "unix-listeners.txt").read_text(),
                   "Unix listener not observed")
    checks.require(status(evidence, "unauthorized-peer") == 403
                   and error_code(evidence, "unauthorized-peer") == "UNAUTHORIZED_PEER",
                   "peer UID check did not fail closed")

    first, replay = load(evidence / "mutation-first.json"), load(evidence / "mutation-retry.json")
    checks.require(status(evidence, "mutation-first") == 202 and first["replayed"] is False,
                   "first receipt wrong")
    checks.require(status(evidence, "mutation-retry") == 202 and replay["replayed"] is True,
                   "retry receipt wrong")
    checks.require(first["operationId"] == replay["operationId"], "retry changed operation")
    checks.require(first["resourceId"] == "normal-resource", "receipt resource missing")
    checks.require(status(evidence, "mutation-conflict") == 409
                   and error_code(evidence, "mutation-conflict") == "IDEMPOTENCY_CONFLICT",
                   "idempotency conflict missing")
    checks.require(status(evidence, "mutation-header-conflict") == 409
                   and error_code(evidence, "mutation-header-conflict")
                       == "IDEMPOTENCY_CONFLICT",
                   "semantic precondition was omitted from request digest")
    side_effects = (evidence / "work/main-state/side-effects.log").read_text().splitlines()
    checks.require(side_effects.count(first["operationId"]) == 1,
                   "retry duplicated synthetic side effect")

    operation = load(evidence / "operation-get.json")
    checks.require(status(evidence, "operation-get") == 200
                   and operation["result"]["resourceId"] == "normal-resource",
                   "operation result metadata missing")
    cancelled = load(evidence / "operation-cancel.json")
    checks.require(status(evidence, "operation-cancel") == 202
                   and cancelled["cancellationAccepted"] is True
                   and cancelled["operation"]["cancelRequested"] is True,
                   "pending cancellation not recorded")
    terminal = load(evidence / "operation-cancel-terminal.json")
    checks.require(status(evidence, "operation-cancel-terminal") == 200
                   and terminal["cancellationAccepted"] is False
                   and terminal["operation"]["checkpoint"] == "test-complete"
                   and terminal["operation"]["result"]["resourceId"] == "normal-resource",
                   "terminal cancellation hid committed work")
    prune = load(evidence / "prune-future.json")
    checks.require(prune == {"remaining": 1, "removed": 1},
                   "terminal/pending key retention wrong")

    crash_db = evidence / "work/crash-state/state.sqlite3"
    checks.require(int((evidence / "crash-process.exit").read_text()) == 86,
                   "receipt crash not injected")
    checks.require(int((evidence / "crash-client.exit").read_text()) != 0,
                   "crashed response appeared successful")
    checks.require(scalar(crash_db, "SELECT count(*) FROM operations") == 1
                   and scalar(crash_db, "SELECT count(*) FROM idempotency_keys") == 1,
                   "receipt was not durable before crash")
    checks.require(not (evidence / "work/crash-state/side-effects.log").exists(),
                   "side effect occurred before crash point")
    crash_operation = scalar(crash_db, "SELECT id FROM operations")
    crash_retry = load(evidence / "crash-retry.json")
    checks.require(status(evidence, "crash-retry") == 202
                   and crash_retry["replayed"] is True
                   and crash_retry["operationId"] == crash_operation,
                   "restart did not recover original receipt")

    expected_status = {
        "lifecycle-no-etag": 200, "lifecycle-current": 200,
        "lifecycle-stale": 412, "replacement-missing": 412,
        "replacement-current": 200,
    }
    for name, expected in expected_status.items():
        checks.require(status(evidence, name) == expected, f"ETag policy failed: {name}")
    checks.require(error_code(evidence, "lifecycle-stale") == "STALE_GENERATION"
                   and error_code(evidence, "replacement-missing") == "STALE_GENERATION",
                   "ETag errors are not typed")

    for name in ("duplicate-json", "unknown-field", "wrong-content-type", "duplicate-header"):
        checks.require(status(evidence, name) == 400
                       and error_code(evidence, name) == "INVALID_ARGUMENT",
                       f"strict request rejection failed: {name}")
    checks.require(status(evidence, "oversized") == 413
                   and error_code(evidence, "oversized") == "PAYLOAD_TOO_LARGE",
                   "oversized body not rejected")

    page_one, page_two = load(evidence / "page-one.json"), load(evidence / "page-two.json")
    checks.require(page_one["items"] == ["alpha", "bravo"], "first page unstable")
    checks.require(page_two["items"] == ["charlie", "delta"], "second page unstable")
    checks.require(not set(page_one["items"]) & set(page_two["items"]), "pages overlap")
    checks.require(status(evidence, "page-tampered") == 400
                   and error_code(evidence, "page-tampered") == "INVALID_ARGUMENT",
                   "tampered cursor accepted")
    checks.require(status(evidence, "overloaded") == 429
                   and error_code(evidence, "overloaded") == "RESOURCE_EXHAUSTED",
                   "connection overload not typed")

    for database in (evidence / "work").glob("*-state/state.sqlite3"):
        checks.require(scalar(database, "PRAGMA integrity_check") == "ok",
                       f"database integrity failed: {database}")
        connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
        try: violations = list(connection.execute("PRAGMA foreign_key_check"))
        finally: connection.close()
        checks.require(not violations, f"foreign key failure: {database}")

    result = {
        "checks": checks.count, "schemaVersion": 1, "status": "ok",
        "systemSHA256": hashlib.sha256((evidence / "system.json").read_bytes()).hexdigest(),
        "crashOperationId": crash_operation,
    }
    (evidence / "validation.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    try: raise SystemExit(main())
    except (AssertionError, KeyError, ValueError, sqlite3.DatabaseError) as error:
        print(f"C02 validation failed: {error}", file=sys.stderr)
        raise SystemExit(1)
