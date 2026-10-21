#!/usr/bin/env python3
import json
import pathlib
import sys


def require(condition: bool, message: str, checks: list[str]) -> None:
    if not condition:
        raise SystemExit(f"F06 validation failed: {message}")
    checks.append(message)


def load_events(path: pathlib.Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def main() -> None:
    arguments = sys.argv[1:]
    # L03B: the Linux runner's attachment is vhost-user; the default is macOS's.
    attachment = "VZFileHandleNetworkDeviceAttachment/SOCK_DGRAM"
    if len(arguments) == 3 and arguments[0] == "--attachment":
        attachment, arguments = arguments[1], arguments[2:]
    if len(arguments) != 1:
        raise SystemExit("usage: validate_f06.py [--attachment KIND] EVIDENCE_DIR")
    root = pathlib.Path(arguments[0])
    report = json.loads((root / "report.json").read_text())
    checks: list[str] = []
    require(report["schemaVersion"] == 1, "report schema is 1", checks)
    require(len(report["runs"]) == 2, "enabled and disabled runs recorded", checks)
    runs = {run["internet"]: run for run in report["runs"]}
    require(set(runs) == {True, False}, "both internet policy modes present", checks)
    for mode, run in runs.items():
        require(run["packetAttachment"] == attachment, f"mode={mode} used the {attachment} attachment", checks)
        require(run["alternateAttachmentCount"] == 0, f"mode={mode} has no alternate network attachment", checks)
        failed = [probe["name"] for probe in run["probes"] if not ((probe["expected"] == "success" and probe["exitCode"] == 0) or (probe["expected"] == "failure" and probe["exitCode"] != 0))]
        require(not failed, f"mode={mode} probe expectations passed", checks)
        events = load_events(pathlib.Path(run["eventsFile"]))
        policy = json.loads((pathlib.Path(run["eventsFile"]).parent / "policy.json").read_text())
        require(len(policy["prohibitedPrefixes"]) > 0, f"mode={mode} policy contains host-derived connected prefixes", checks)
        require(any(event.get("kind") == "ready" for event in events), f"mode={mode} helper became ready", checks)
        require(any(event.get("kind") == "dial-decision" and not event.get("allowed") for event in events), f"mode={mode} recorded denied final dial", checks)
        require(any(event.get("kind") == "dial-decision" and event.get("reason") == "host-service-grant" for event in events), f"mode={mode} recorded explicit host grant", checks)
        require(any(event.get("kind") == "frame-denied" and event.get("reason") in {"spoofed-source-ip", "spoofed-arp-ip"} for event in events), f"mode={mode} rejected spoofed guest IP", checks)
        require(any(event.get("kind") == "frame-denied" and event.get("reason") == "spoofed-source-mac" for event in events), f"mode={mode} rejected spoofed guest MAC", checks)
        require(any(event.get("kind") == "frame-denied" and event.get("reason") == "unsupported-ipv6" for event in events), f"mode={mode} rejected IPv6 frame", checks)
    enabled, disabled = runs[True], runs[False]
    require(enabled["routeSuspensionClosedFlow"], "route uncertainty closed an active flow", checks)
    require(enabled["helperKilled"] and enabled["vmResponsiveAfterHelperKill"], "helper kill failed closed while VM control remained responsive", checks)
    disabled_events = load_events(pathlib.Path(disabled["eventsFile"]))
    require(any(event.get("kind") == "dns-decision" and event.get("reason") == "internet-disabled" for event in disabled_events), "internet=false refused recursive DNS", checks)
    require(any(event.get("kind") == "dial-decision" and event.get("reason") == "internet-disabled" for event in disabled_events), "internet=false denied external dial", checks)
    require(report["peerGrantRejected"], "peer grants rejected by policy suite", checks)
    require(report["mappedAddressCanonicalized"], "mapped IPv6 canonicalization covered", checks)
    require(report["noGuestAdminAPI"], "guest administration probe denied", checks)
    require((root / "routes.txt").stat().st_size > 0, "host route snapshot captured", checks)
    print(json.dumps({"status": "passed", "checks": checks, "count": len(checks)}, indent=2))


if __name__ == "__main__":
    main()
