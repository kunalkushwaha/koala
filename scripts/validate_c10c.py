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


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while block := handle.read(4 << 20):
            digest.update(block)
    return digest.hexdigest()


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: validate_c10c.py EVIDENCE REPOSITORY")
    root, repository = Path(sys.argv[1]), Path(sys.argv[2])
    report = json.loads((root / "report.json").read_text())
    checks: list[str] = []

    def require(value: bool, label: str) -> None:
        if not value:
            raise SystemExit(f"FAIL: {label}")
        checks.append(label)

    require(report["schemaVersion"] == 1, "fixture report schema is version one")
    profiles = {value["profile"]: value for value in report["profiles"]}
    require(set(profiles) == {"lean", "full"}, "fixture contains exactly lean and full evidence")

    expected_digests: set[str] = set()
    expected_references: set[tuple[str, str, str]] = set()
    for profile, value in profiles.items():
        require(value["initialPruneBlocked"] and value["protectedBundles"],
                f"{profile} selected and historical bundles resisted prune")
        require(value["unusedBundlePruned"], f"{profile} unused bundle was pruned")
        require(value["diskIdentityStable"] and value["diskCapacityStable"],
                f"{profile} persistent disk identity and capacity stayed fixed")
        require(value["sentinel"] == "koala-runtime-persistence-v1",
                f"{profile} guest-written sentinel survived rollback boot")
        require(value["failedGeneration"] == 3 and value["failedState"] == "Failed" and
                value["failedDiagnosticsRetained"],
                f"{profile} generation three retained confirmed boot-failure diagnostics")
        require(value["finalGeneration"] == 4 and
                value["finalRuntimeDigest"] == value["updateRuntimeDigest"],
                f"{profile} explicit rollback appended generation four")
        boots = value["successfulBoots"]
        require([boot["generation"] for boot in boots] == [1, 2, 4],
                f"{profile} successful boot generations are 1, 2, and 4")
        require([boot["runtimeDigest"] for boot in boots] == [
                    value["initialRuntimeDigest"], value["updateRuntimeDigest"],
                    value["updateRuntimeDigest"]],
                f"{profile} boots selected initial, update, and rollback identities")
        require(all(boot["ready"] and boot["persistenceProbe"] and
                    boot["terminationConfirmed"] and
                    boot["runtimeDigest"] == boot["planRuntimeDigest"] and
                    boot["planProfile"] == profile for boot in boots),
                f"{profile} successful boots reached ready with matching plans and confirmed stops")
        disk_identities = {(boot["writableDevice"], boot["writableInode"],
                            boot["writableSize"]) for boot in boots}
        require(len(disk_identities) == 1,
                f"{profile} all successful boots attached the same persistent disk")

        initial, update, failed = (value["initialRuntimeDigest"],
                                   value["updateRuntimeDigest"],
                                   value["failedRuntimeDigest"])
        expected_digests.update((initial, update, failed))
        expected_references.update({
            (initial, "vm_spec", f"{value['vmID']}:1"),
            (initial, "rollback", f"{value['vmID']}:1"),
            (update, "vm_spec", f"{value['vmID']}:2"),
            (update, "rollback", f"{value['vmID']}:2"),
            (failed, "vm_spec", f"{value['vmID']}:3"),
            (failed, "rollback", f"{value['vmID']}:3"),
            (update, "vm_spec", f"{value['vmID']}:4"),
        })

        for generation in (1, 2, 3, 4):
            run = root / "boots" / f"run-{profile}-{generation}"
            plan = json.loads((run / "plan.json").read_text())
            bootstrap = json.loads((run / "bootstrap.json").read_text())
            expected = {1: initial, 2: update, 3: failed, 4: update}[generation]
            require(plan["profile"] == profile and plan["runtimeDigest"] == expected and
                    bootstrap["specGeneration"] == generation and
                    bootstrap["runtimeDigest"] == expected,
                    f"{profile} generation {generation} plan/bootstrap bind committed identity")
            for prefix in ("kernel", "initialFilesystem", "rootFilesystem",
                           "writableFilesystem"):
                path = Path(plan[f"{prefix}Path"])
                identity = plan[f"{prefix}Identity"]
                observed = os.lstat(path)
                require(stat.S_ISREG(observed.st_mode) and not path.is_symlink() and
                        identity == {"device": observed.st_dev, "inode": observed.st_ino,
                                     "sizeBytes": observed.st_size},
                        f"{profile} generation {generation} {prefix} identity still matches")
            events = [json.loads(line) for line in (run / "events.jsonl").read_text().splitlines()]
            require([event["sequence"] for event in events] == list(range(1, len(events) + 1)),
                    f"{profile} generation {generation} journal is contiguous")
            kinds = [event["kind"] for event in events]
            if generation == 3:
                require("boot-failed" in kinds and "ready" not in kinds and "stopped" in kinds,
                        f"{profile} generation three journal records failed boot and teardown")
            else:
                require("persistence-probe-ok" in kinds and "ready" in kinds and
                        "stopped" in kinds,
                        f"{profile} generation {generation} journal records persistence and stop")

    connection = sqlite3.connect(root / "state/state.sqlite3")
    connection.row_factory = sqlite3.Row
    try:
        require(connection.execute("pragma integrity_check").fetchone()[0] == "ok",
                "SQLite integrity check passed")
        require(not connection.execute("pragma foreign_key_check").fetchall(),
                "SQLite foreign keys passed")
        require(connection.execute("pragma user_version").fetchone()[0] == CURRENT_SCHEMA,
                "state schema migrated to current version")
        for profile, value in profiles.items():
            vm = dict(connection.execute(
                "select id,current_spec_generation,observed_state from vms where id=?",
                (value["vmID"],)).fetchone())
            require(vm == {"id": value["vmID"], "current_spec_generation": 4,
                           "observed_state": "Stopped"},
                    f"{profile} VM is stopped at generation four")
            specs = [dict(row) for row in connection.execute(
                "select generation,normalized_json,image_digest,runtime_digest,profile_id "
                "from vm_specs where vm_id=? order by generation", (value["vmID"],))]
            require([row["runtime_digest"] for row in specs] == [
                        value["initialRuntimeDigest"], value["updateRuntimeDigest"],
                        value["failedRuntimeDigest"], value["updateRuntimeDigest"]],
                    f"{profile} immutable spec history records forward, failure, rollback")
            require(len({row["image_digest"] for row in specs}) == 1 and
                    len({row["profile_id"] for row in specs}) == 1,
                    f"{profile} image and profile identities never changed")
            normalized = []
            for row in specs:
                document = json.loads(row["normalized_json"])
                require(document["runtime"]["bundleDigest"] == row["runtime_digest"],
                        f"{profile} generation {row['generation']} normalized selector matches")
                document.pop("runtime")
                normalized.append(document)
            require(all(document == normalized[0] for document in normalized),
                    f"{profile} runtime selector is the only normalized spec change")
            starts = [tuple(row) for row in connection.execute(
                "select id,state,error_code from operations where vm_id=? and kind='start' "
                "order by id", (value["vmID"],))]
            require(starts == [
                        (f"start-{profile}-1", "succeeded", None),
                        (f"start-{profile}-2", "succeeded", None),
                        (f"start-{profile}-3", "failed", "BOOT_FAILED"),
                        (f"start-{profile}-4", "succeeded", None)],
                    f"{profile} durable start operations preserve the failed generation")
        references = {tuple(row) for row in connection.execute(
            "select digest,owner_kind,owner_id from artifact_refs")}
        require(references == expected_references,
                "VM-spec and rollback references exactly protect immutable generations")
        require(not connection.execute(
            "select 1 from artifact_refs where owner_kind='operation'").fetchall(),
                "terminal runtime operations retain no temporary prune pins")
        require(not connection.execute(
            "select 1 from leases where released_at is null").fetchall() and
                not connection.execute(
                    "select 1 from reservations where released_at is null").fetchall(),
                "all run leases and reservations were released after confirmed teardown")
        require(not connection.execute(
            "select 1 from runs where termination_confirmed_at is null").fetchall(),
                "every real VM run has confirmed termination")
        registered = {row[0] for row in connection.execute(
            "select digest from artifacts where kind='runtime-bundle'")}
        require(registered == expected_digests,
                "artifact registry retains exactly referenced runtime bundles")
    finally:
        connection.close()

    public_key = Ed25519PublicKey.from_public_bytes(
        base64.b64decode(report["publicKeyBase64"], validate=True))
    for digest in sorted(expected_digests):
        bundle = root / "runtime/bundles/sha256" / digest.removeprefix("sha256:")
        manifest_bytes = (bundle / "manifest.json").read_bytes()
        manifest = json.loads(manifest_bytes)
        envelope = json.loads((bundle / "signature.json").read_bytes())
        require(canonical(manifest) == manifest_bytes and manifest["runtimeDigest"] == digest,
                f"{digest} canonical signed manifest matches content address")
        require(envelope["payloadSHA256"] == hashlib.sha256(manifest_bytes).hexdigest(),
                f"{digest} signature envelope binds manifest bytes")
        public_key.verify(base64.b64decode(envelope["signatureBase64"], validate=True),
                          manifest_bytes)
        require(True, f"{digest} Ed25519 signature verified independently")
        for artifact in manifest["artifacts"]:
            path = bundle / "blobs/sha256" / artifact["sha256"]
            observed = os.lstat(path)
            require(stat.S_ISREG(observed.st_mode) and not path.is_symlink() and
                    stat.S_IMODE(observed.st_mode) & 0o077 == 0 and
                    observed.st_size == artifact["sizeBytes"] and
                    sha256(path) == artifact["sha256"],
                    f"{digest} {artifact['role']} is private verified content")

    for digest in ("sha256:" + "d" * 64, "sha256:" + "1" * 64):
        require(not (root / "runtime/bundles/sha256" /
                     digest.removeprefix("sha256:")).exists(),
                f"{digest} unreferenced bundle directory was reclaimed")
    require((repository / "docs/contracts/state.sql").read_bytes() ==
            (repository / "Sources/KoalaCore/Resources/state-v1.sql").read_bytes(),
            "frozen schema copies remain byte-identical")
    print(json.dumps({"status": "pass", "checks": len(checks), "details": checks}, indent=2))


if __name__ == "__main__":
    main()
