#!/usr/bin/env python3
import base64
import hashlib
import json
import os
import sqlite3
import stat
import sys
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from koala_schema import current_schema_version

CURRENT_SCHEMA = current_schema_version()


def canonical(value) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_c10b.py EVIDENCE REPOSITORY")
    root, repository = Path(sys.argv[1]), Path(sys.argv[2])
    report = json.loads((root / "report.json").read_text())
    checks: list[str] = []

    def require(value: bool, label: str) -> None:
        if not value:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    require(report["acceptedPinBlockedDeletion"] is True,
            "accepted target was pinned before verification")
    require(report["replayedOriginalOperation"] is True,
            "idempotent retry returned original operation")
    require(report["recovery"] == [{"operationId": "update-c10b", "state": "succeeded"}],
            "replacement service recovered accepted update")
    require(report["rejectedErrorCode"] == "RUNTIME_INCOMPATIBLE",
            "incompatible bundle failed with stable code")
    require(report["finalGeneration"] == 3 and
            report["finalRuntimeDigest"] == report["currentDigest"] and
            report["finalState"] == "Stopped",
            "explicit rollback created generation three and remained stopped")

    connection = sqlite3.connect(root / "state/state.sqlite3")
    connection.row_factory = sqlite3.Row
    try:
        require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                "SQLite integrity check passed")
        require(not connection.execute("pragma foreign_key_check").fetchall(),
                "SQLite foreign keys passed")
        require(connection.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                "state schema migrated to current version")
        vm = dict(connection.execute(
            "select id,current_spec_generation,observed_state from vms").fetchone())
        require(vm == {"id": report["vmID"], "current_spec_generation": 3,
                       "observed_state": "Stopped"},
                "VM points atomically at rolled-back generation")
        specs = [dict(row) for row in connection.execute(
            "select generation,normalized_json,image_digest,runtime_digest,profile_id "
            "from vm_specs order by generation")]
        require([row["runtime_digest"] for row in specs] == [
            report["currentDigest"], report["targetDigest"], report["currentDigest"]],
            "spec history is append-only forward then rollback")
        require(len({row["image_digest"] for row in specs}) == 1 and
                len({row["profile_id"] for row in specs}) == 1,
                "image and profile identities never changed")
        normalized = []
        for row in specs:
            value = json.loads(row["normalized_json"])
            require(value["runtime"]["bundleDigest"] == row["runtime_digest"],
                    f"generation {row['generation']} normalized runtime matches column")
            value.pop("runtime")
            normalized.append(value)
        require(normalized[0] == normalized[1] == normalized[2],
                "only normalized runtime selector changed")

        operations = {row["id"]: dict(row) for row in connection.execute(
            "select id,state,checkpoint,error_code from operations "
            "where kind='runtime.update' order by id")}
        require(operations["update-c10b"]["state"] == "succeeded" and
                operations["update-c10b"]["checkpoint"] == "committed",
                "forward operation committed")
        require(operations["reject-c10b"]["state"] == "failed" and
                operations["reject-c10b"]["error_code"] == "RUNTIME_INCOMPATIBLE",
                "rejected operation is terminal without mutation")
        require(operations["rollback-c10b"]["state"] == "succeeded",
                "rollback operation committed")
        require(connection.execute(
            "select count(*) from operations where kind='runtime.update' "
            "and state in ('pending','running')").fetchone()[0] == 0,
                "no runtime update remained nonterminal")
        keys = list(connection.execute(
            "select key,expires_at from idempotency_keys order by key"))
        require(len(keys) == 2 and all(row["expires_at"] for row in keys),
                "terminal idempotency keys have bounded expiry")

        references = [tuple(row) for row in connection.execute(
            "select digest,owner_kind,owner_id from artifact_refs order by 1,2,3")]
        require(not [row for row in references if row[1] == "operation"],
                "terminal operations retain no temporary artifact pin")
        expected = {
            (report["currentDigest"], "vm_spec", f"{report['vmID']}:1"),
            (report["currentDigest"], "rollback", f"{report['vmID']}:1"),
            (report["currentDigest"], "vm_spec", f"{report['vmID']}:3"),
            (report["targetDigest"], "rollback", f"{report['vmID']}:2"),
            (report["targetDigest"], "vm_spec", f"{report['vmID']}:2"),
        }
        require(set(references) == expected,
                "VM-spec and rollback references match immutable generations")
        require(connection.execute(
            "select count(*) from artifacts where kind='runtime-bundle'").fetchone()[0] == 3,
                "runtime artifact registry retained all fixture bundles")
    finally:
        connection.close()

    expected_crash = {
        ("accept", "before"): (None, 1, 1, 0),
        ("accept", "after"): ("pending", 1, 1, 1),
        ("commit", "before"): ("pending", 1, 1, 1),
        ("commit", "after"): ("succeeded", 2, 2, 0),
    }
    for (stage, phase), expected in expected_crash.items():
        transaction = root / f"transaction-{stage}-{phase}"
        snapshot = json.loads((transaction / "crash-snapshot.json").read_text())
        actual = (snapshot["operationState"], snapshot["generation"],
                  snapshot["specCount"], snapshot["operationPins"])
        require(snapshot["exitStatus"] == 86 and actual == expected,
                f"{stage} {phase}-commit crash exposed only a complete transaction")
        require(snapshot["integrity"] == "ok" and
                snapshot["foreignKeyViolations"] == 0,
                f"{stage} {phase}-commit crash preserved database integrity")
        recovery = json.loads((transaction / "recovery-report.json").read_text())
        require(recovery == {
                    "generation": 2, "operationState": "succeeded",
                    "runtimeDigest": report["targetDigest"],
                }, f"{stage} {phase}-commit crash converged exactly once")
        crash_connection = sqlite3.connect(transaction / "state/state.sqlite3")
        try:
            require(crash_connection.execute(
                "select count(*) from vm_specs where vm_id='vm-transaction'"
            ).fetchone()[0] == 2 and crash_connection.execute(
                "select count(*) from artifact_refs where owner_kind='operation'"
            ).fetchone()[0] == 0,
                    f"{stage} {phase}-commit recovery left no duplicate spec or temporary pin")
        finally:
            crash_connection.close()

    public_key = Ed25519PublicKey.from_public_bytes(
        base64.b64decode(report["publicKeyBase64"], validate=True))
    for digest in [report["currentDigest"], report["targetDigest"], report["rejectedDigest"]]:
        bundle = root / "runtime/bundles/sha256" / digest.removeprefix("sha256:")
        manifest_path, signature_path = bundle / "manifest.json", bundle / "signature.json"
        manifest_bytes = manifest_path.read_bytes()
        manifest, envelope = json.loads(manifest_bytes), json.loads(signature_path.read_bytes())
        require(canonical(manifest) == manifest_bytes,
                f"{digest} manifest is canonical")
        require(manifest["runtimeDigest"] == digest,
                f"{digest} signed identity matches path")
        require(envelope["payloadSHA256"] == hashlib.sha256(manifest_bytes).hexdigest(),
                f"{digest} envelope binds canonical manifest")
        public_key.verify(base64.b64decode(envelope["signatureBase64"], validate=True),
                          manifest_bytes)
        require(True, f"{digest} Ed25519 signature verified independently")
        for artifact in manifest["artifacts"]:
            path = bundle / "blobs/sha256" / artifact["sha256"]
            data = path.read_bytes()
            mode = stat.S_IMODE(os.lstat(path).st_mode)
            require(not path.is_symlink() and mode & 0o077 == 0,
                    f"{digest} {artifact['role']} is owner-private regular data")
            require(len(data) == artifact["sizeBytes"] and
                    hashlib.sha256(data).hexdigest() == artifact["sha256"],
                    f"{digest} {artifact['role']} size and digest match")

    require((repository / "docs/contracts/state.sql").read_bytes() ==
            (repository / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes(),
            "frozen schema copies remain byte-identical")
    print(json.dumps({"status": "pass", "checks": len(checks), "details": checks}, indent=2))


if __name__ == "__main__":
    main()
