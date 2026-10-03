#!/usr/bin/env python3
"""Independently validate retained W07A release-fixture evidence."""

from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path


class Checks:
    def __init__(self):
        self.count = 0

    def require(self, condition: bool, message: str) -> None:
        self.count += 1
        if not condition:
            raise AssertionError(message)


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_w07a.py EVIDENCE_DIRECTORY", file=sys.stderr)
        return 2
    evidence = Path(sys.argv[1]).resolve()
    checks = Checks()
    try:
        normalized = load(evidence / "normalized-minimal.json")
        spec = normalized["spec"]
        checks.require(spec["profile"] == "lean", "raw OCI profile did not default to lean")
        checks.require(
            spec["resources"] == {"vcpus": 1, "memoryMiB": 256, "diskMiB": 1024},
            "lean resource defaults drifted")
        checks.require(
            spec["network"] == {"internet": True, "allow": [], "publish": []},
            "network defaults drifted")
        checks.require(
            spec["process"] == {} and spec["shares"] == [] and spec["volumes"] == []
            and spec["secrets"] == [] and spec["labels"] == {},
            "collection/process defaults drifted")

        catalog = load(evidence / "normalized-catalog.json")["spec"]
        checks.require("profile" not in catalog and "resources" not in catalog,
                       "unresolved catalog values were invented offline")
        checks.require(catalog["network"]["internet"] is True,
                       "catalog request did not receive safe deterministic defaults")

        exported = load(evidence / "export.json")
        export_spec = exported["spec"]
        checks.require(export_spec["image"]["digest"] == "sha256:" + "a" * 64,
                       "export image digest is not pinned")
        checks.require(export_spec["runtime"]["bundleDigest"] == "sha256:" + "b" * 64,
                       "export runtime digest is not pinned")
        checks.require(export_spec["profile"] == "lean" and
                       export_spec["resources"] == {
                           "vcpus": 1, "memoryMiB": 256, "diskMiB": 1024},
                       "export lacks resolved profile resources")
        checks.require(export_spec["shares"][0]["source"] == "/tmp/koala-explicit-share",
                       "export lost an explicit host grant")
        checks.require(export_spec["secrets"] == [{
            "name": "build-token", "destination": "/run/secrets/token", "mode": "file"}],
            "export did not retain only the named secret reference")

        serialized = json.dumps(exported, sort_keys=True)
        for forbidden in ("secret-value-sentinel", "credentialState", "observedState", "runId"):
            checks.require(forbidden not in serialized, f"export leaked {forbidden}")

        expected_errors = {
            "duplicate-error.json": ("DUPLICATE_KEY", "/kind"),
            "inline-error.json": ("INVALID_SPEC", "/spec/secrets/0/value"),
            "version-error.json": ("UNSUPPORTED_VERSION", "/apiVersion"),
            "daemon-mode-error.json": ("INSECURE_CONFIGURATION_FILE", ""),
        }
        for name, expected in expected_errors.items():
            actual = load(evidence / name)
            checks.require((actual["code"], actual["pointer"]) == expected,
                           f"wrong stable diagnostic in {name}: {actual}")

        daemon = load(evidence / "daemon-default.json")
        checks.require(daemon["kind"] == "DaemonConfiguration" and
                       daemon["settings"]["logs"]["totalMiB"] == 256,
                       "absent daemon file did not select frozen defaults")
        checks.require((evidence / "side-effects-before.txt").read_bytes() ==
                       (evidence / "side-effects-after.txt").read_bytes(),
                       "validation changed isolated filesystem state")

        symbols = (evidence / "undefined-symbols.txt").read_text(
            encoding="utf-8", errors="replace")
        # Foundation itself links libsqlite3 on macOS. The isolated before/after
        # check above detects filesystem writes; this symbol check focuses on
        # direct privileged APIs that the parser must never invoke.
        for forbidden in ("SecItem", "VZVirtualMachine"):
            checks.require(forbidden not in symbols,
                           f"validation fixture links forbidden side-effect API {forbidden}")

        contract = load(evidence / "f10-report.json")
        checks.require(contract["status"] == "ok" and contract["checks"] >= 85,
                       "corrected frozen contract did not pass F10 validation")

        report = {
            "schemaVersion": 1,
            "status": "ok",
            "checks": checks.count,
            "binarySHA256": hashlib.sha256(
                (evidence / "koala-configuration-fixture").read_bytes()).hexdigest(),
            "normalizedExportSHA256": hashlib.sha256(
                (evidence / "export.json").read_bytes()).hexdigest(),
        }
        (evidence / "report.json").write_text(
            json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    except Exception as error:
        print(f"W07A verification failed: {error}", file=sys.stderr)
        return 1
    print(f"W07A verification passed: {checks.count} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
