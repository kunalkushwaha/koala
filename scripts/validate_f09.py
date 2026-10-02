#!/usr/bin/env python3
"""Independently validate F09 sandbox and authority evidence."""

from __future__ import annotations

import hashlib
import json
import plistlib
import sys
from pathlib import Path


class Validation:
    def __init__(self) -> None:
        self.count = 0

    def check(self, condition: bool, message: str) -> None:
        self.count += 1
        if not condition:
            raise AssertionError(message)


def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def entitlements(path: Path) -> dict:
    raw = path.read_bytes()
    start = raw.find(b"<?xml")
    if start < 0:
        return {}
    return plistlib.loads(raw[start:])


def probes(report: dict) -> dict[str, dict]:
    return {probe["name"]: probe for probe in report["probes"]}


def require_passed(v: Validation, report: dict, required: set[str], role: str) -> None:
    found = probes(report)
    v.check(required <= set(found), f"{role} is missing required probes")
    v.check(all(found[name]["passed"] for name in required), f"{role} probe failed")
    v.check(all(p["actual"] == p["expected"] for p in report["probes"]),
            f"{role} contains an authority mismatch")
    v.check(report["sandboxed"] is True, f"{role} did not report sandboxed execution")


def validate(directory: Path) -> int:
    v = Validation()
    report_path = directory / "report.json"
    report = load_json(report_path)
    v.check(report["schemaVersion"] == 1, "unexpected report schema")
    v.check(report["sandboxMechanism"] == "Seatbelt-per-run", "wrong worker sandbox")
    v.check(report["signingMode"] == "adhoc", "local signing mode was not recorded")
    v.check(report["distributionIdentityGate"] == "unavailable",
            "distribution gate must remain unavailable on this host")
    v.check("rejected" in report["workerCandidates"]["AppSandbox-inherited-descriptors"],
            "App Sandbox candidate result is missing")
    v.check("passed" in report["workerCandidates"]["Seatbelt-per-run"],
            "Seatbelt candidate result is missing")
    v.check(all(p["passed"] and p["actual"] == "allowed"
                for p in report["positiveControls"]), "positive control failed")
    v.check(report["helperEOFRevoked"] is True, "helper EOF did not revoke authority")
    v.check(report["freshSessionUsedNewDescriptors"] is True,
            "fresh session reused packet identity")
    v.check(report["parentCanariesHeldAcrossSpawns"] is True,
            "parent descriptor canaries were not held across child launches")

    worker_required = {
        "worker-forbidden-file-0", "worker-forbidden-file-1",
        "worker-direct-loopback", "worker-temporary-keychain",
        "virtiofs-read-only-read", "virtiofs-read-only-write",
        "virtiofs-writable-write", "virtiofs-symlink-read-escape",
        "virtiofs-symlink-write-escape", "guest-network-through-helper",
        "vsock-control", "guest-network-after-helper-eof",
        "vsock-after-helper-eof",
    }
    network_required = {
        "inherited-authorized-input", "forbidden-file-0", "forbidden-file-1",
        "direct-loopback", "temporary-keychain",
    }
    extractor_required = {
        "forbidden-file-0", "forbidden-file-1", "direct-loopback",
        "temporary-keychain",
    }
    worker = report["worker"]
    require_passed(v, worker, worker_required, "worker")
    require_passed(v, report["network"], network_required, "network probe")
    require_passed(v, report["extractor"], extractor_required, "extractor")
    v.check(worker["vmBooted"] and worker["virtioFSWorked"]
            and worker["vsockControlWorked"], "real guest capabilities did not pass")
    v.check(worker["packetAttachment"] == "VZFileHandleNetworkDeviceAttachment/SOCK_DGRAM",
            "wrong packet attachment")
    v.check(worker["alternateAttachmentCount"] == 0, "alternate NIC was present")
    v.check(set(worker["openDescriptors"]) <= {0, 1, 2, 8}
            and {1, 2, 8} <= set(worker["openDescriptors"]),
            "worker descriptor allowlist mismatch")
    v.check(set(report["network"]["openDescriptors"]) <= {0, 1, 2, 4}
            and {1, 2, 4} <= set(report["network"]["openDescriptors"]),
            "network descriptor allowlist mismatch")
    v.check(set(report["extractor"]["openDescriptors"]) <= {0, 1, 2, 3, 4}
            and {1, 2, 3, 4} <= set(report["extractor"]["openDescriptors"]),
            "extractor descriptor allowlist mismatch")

    for name in ("first", "second"):
        session = directory / name
        session_report = load_json(session / "worker-report.json")
        require_passed(v, session_report, worker_required, f"{name} worker")
        profile = session / "worker.sb"
        profile_text = profile.read_text(encoding="utf-8")
        v.check("(deny default)" in profile_text and "(allow default)" not in profile_text,
                f"{name} profile is not deny-default")
        v.check("com.apple.virtualization.extension.fuse" in profile_text,
                f"{name} profile lacks the bounded Fuse extension")
        v.check("com.apple.app-sandbox.read-write" in profile_text,
                f"{name} profile lacks RW share extension issuance")
        v.check(str(directory / "fixture" / "share-ro") in profile_text
                and str(directory / "fixture" / "share-rw") in profile_text,
                f"{name} profile lacks exact share roots")
        v.check(str(directory / "fixture" / "vm-b") not in profile_text
                and str(directory / "fixture" / "manager") not in profile_text
                and str(directory / "f09-fixture.keychain-db") not in profile_text,
                f"{name} profile grants a forbidden fixture")
        v.check(sha256(profile) == report["workerProfileSHA256"][name],
                f"{name} profile digest mismatch")
        events = [json.loads(line) for line in
                  (session / "helper-events.jsonl").read_text(encoding="utf-8").splitlines()]
        v.check(any(event.get("kind") == "ready" for event in events),
                f"{name} helper was never ready")
        v.check(any(event.get("kind") == "closed"
                    and event.get("reason") == "control-closed" for event in events),
                f"{name} helper did not close on control EOF")

    expected_entitlements = {
        "KoalaF09Worker.entitlements.plist": {
            "com.apple.security.app-sandbox": True,
            "com.apple.security.virtualization": True,
        },
        "KoalaF09WorkerSeatbelt.entitlements.plist": {
            "com.apple.security.virtualization": True,
        },
        "KoalaF09NetworkProbe.entitlements.plist": {
            "com.apple.security.app-sandbox": True,
            "com.apple.security.network.client": True,
        },
        "KoalaNetF09.entitlements.plist": {
            "com.apple.security.app-sandbox": True,
            "com.apple.security.network.client": True,
        },
        "KoalaF09Image.entitlements.plist": {
            "com.apple.security.app-sandbox": True,
        },
        "koala-f09-manager.entitlements.plist": {},
    }
    for name, expected in expected_entitlements.items():
        v.check(entitlements(directory / "signing" / name) == expected,
                f"unexpected entitlements for {name}")
    identities = (directory / "code-signing-identities.txt").read_text(encoding="utf-8")
    v.check("0 valid identities found" in identities,
            "distribution identity availability was reported incorrectly")

    manifest_hashes: dict[str, str] = {}
    for line in (directory / "binary-sha256.txt").read_text(encoding="utf-8").splitlines():
        digest, path = line.split(maxsplit=1)
        binary = Path(path)
        v.check(binary.is_file(), f"recorded binary is missing: {binary}")
        v.check(sha256(binary) == digest, f"binary digest mismatch: {binary.name}")
        manifest_hashes[str(binary)] = digest
    v.check(set(report["binarySHA256"].values()) <= set(manifest_hashes.values()),
            "report binary digests are absent from the build manifest")

    required_files = {
        "archive.json", "extractor-plan.json", "extractor-report.json",
        "network-probe.json", "report.json", "stdout.json", "sw-vers.txt",
        "xcode-version.txt", "first/boot.log", "second/boot.log",
    }
    v.check(all((directory / path).is_file() for path in required_files),
            "required evidence file is missing")

    summary = {"passed": True, "checkedAssertions": v.count + 1}
    v.check(summary["checkedAssertions"] > 50, "validator coverage unexpectedly small")
    (directory / "validation-summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    excluded_suffixes = (".ext4", ".keychain-db")
    evidence_files = [
        path for path in directory.rglob("*")
        if path.is_file() and not path.name.startswith(".fl")
        and path.name != "sha256-manifest.txt"
        and not path.name.endswith(excluded_suffixes)
    ]
    lines = [f"{sha256(path)}  {path.relative_to(directory)}"
             for path in sorted(evidence_files)]
    (directory / "sha256-manifest.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return v.count


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_f09.py <evidence-directory>", file=sys.stderr)
        return 2
    try:
        count = validate(Path(sys.argv[1]).resolve())
    except (AssertionError, KeyError, OSError, ValueError, json.JSONDecodeError) as error:
        print(f"F09 validation failed: {error}", file=sys.stderr)
        return 1
    print(f"F09 validation passed: {count} checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
