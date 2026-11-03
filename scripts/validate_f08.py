#!/usr/bin/env python3
import json
import pathlib
import sys


def require(condition: bool, message: str, checks: list[str]) -> None:
    if not condition:
        raise SystemExit(f"F08 validation failed: {message}")
    checks.append(message)


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: validate_f08.py EVIDENCE_DIR")
    root = pathlib.Path(sys.argv[1])
    report = json.loads((root / "report.json").read_text())
    checks: list[str] = []
    require(report["schemaVersion"] == 1, "report schema is 1", checks)
    require(report["unsupportedPairRejected"], "unsupported full-profile pair rejected", checks)
    require(report["oneFileHandleNIC"], "one file-handle NIC recorded", checks)
    require(report["privilegedContainerBoundaryHeld"], "privileged container host boundary held", checks)
    require(report["persistedAcrossCleanRestart"], "clean restart persistence passed", checks)
    require(report["persistedAcrossForcedRestart"], "forced restart persistence passed", checks)
    defaults = report["selectedDefaults"]
    require(defaults["cpus"] == 2 and defaults["diskMiB"] == 8192
            and defaults["memoryMiB"] in (1024, 2048),
            "full-profile defaults selected from candidates", checks)
    candidates = report["memoryCandidates"]
    require(len(candidates) == 1 and candidates[0]["memoryMiB"] == 1024
            and candidates[0]["diskMiB"] == 8192,
            "1 GiB/8 GiB lower candidate recorded", checks)
    candidate = candidates[0]
    require(candidate["requiredHeadroomKiB"] == 256 * 1024,
            "candidate 25 percent RAM threshold recorded", checks)
    if candidate["qualified"]:
        require(candidate["workflowPassed"], "qualified candidate completed workflow", checks)
        require(candidate["minimumAvailableKiB"] >= candidate["requiredHeadroomKiB"],
                "qualified candidate retained RAM headroom", checks)
        require(candidate["guestFreeBytes"] >= 2 << 30,
                "qualified candidate retained disk margin", checks)
        require(defaults["memoryMiB"] == 1024,
                "qualified 1 GiB candidate selected", checks)
        selected_workflow = "candidate-1024-full-workflow"
    else:
        require(defaults["memoryMiB"] == 2048,
                "rejected 1 GiB candidate retained 2 GiB default", checks)
        selected_workflow = "selected-2048-full-workflow"
    expected_boots = {
        "baseline-full-workflow",
        selected_workflow,
        "after-clean-restart",
        "after-forced-restart",
    }
    boots = {item["kind"]: item for item in report["boots"]}
    require(set(boots) == expected_boots, "all boot phases recorded", checks)
    for name, boot in boots.items():
        require(boot["bootMilliseconds"] > 0, f"{name} boot time recorded", checks)
        expected_memory = 2048 if name == "baseline-full-workflow" else defaults["memoryMiB"]
        require(boot["memoryMiB"] == expected_memory, f"{name} used expected RAM", checks)
        require(bool(boot["probes"]), f"{name} has probes", checks)
        for probe in boot["probes"]:
            expected_success = probe["expected"] == "success" and probe["exitCode"] == 0
            expected_failure = probe["expected"] == "failure" and probe["exitCode"] != 0
            require(expected_success or expected_failure, f"{name}/{probe['name']} matched direction", checks)
    for name in ("baseline-full-workflow", selected_workflow):
        probes = {item["name"]: item for item in boots[name]["probes"]}
        nonzero = probes.get("control-exec-nonzero", {})
        require(nonzero.get("exitCode") == 23
                and nonzero.get("stdout") == "control-out"
                and nonzero.get("stderr") == "control-err",
                f"{name} preserved nonzero agent exec status and streams", checks)
        diagnostics = probes.get("docker-diagnostics-recorded", {})
        diagnostic_output = diagnostics.get("stdout", "")
        require(diagnostics.get("exitCode") == 0
                and "Storage Driver: overlay2" in diagnostic_output
                and "Cgroup Version: 2" in diagnostic_output
                and "docker0" in diagnostic_output
                and "veth" in diagnostic_output
                and "table ip nat" in diagnostic_output,
                f"{name} retained Docker, cgroup, bridge, veth and nft diagnostics", checks)
    require(boots["baseline-full-workflow"]["terminationMethod"] == "clean",
            "baseline stopped through systemd", checks)
    require(boots[selected_workflow]["terminationMethod"] == "clean",
            "selected workflow stopped through systemd", checks)
    require(boots["after-clean-restart"]["terminationMethod"] == "forced",
            "forced-stop setup was recorded after clean restart", checks)
    require(boots["after-forced-restart"]["terminationMethod"] == "forced",
            "final forced stop was recorded", checks)
    storage = report["storage"]
    require(storage["logicalBytes"] >= 8192 << 20, "logical disk capacity recorded", checks)
    require(storage["allocatedBeforeBytes"] < storage["logicalBytes"], "template clone remained sparse", checks)
    require(storage["guestFreeAfterWorkflowBytes"] >= 2 << 30, "workflow retained two GiB free", checks)
    require(storage["engineFilesystem"] == "ext4", "engine data is ext4-backed", checks)
    require(storage["engineOutsideControlOverlay"], "engine data is outside control overlay", checks)
    require(storage["fillReachedENOSPC"], "guest fill reached disk boundary", checks)
    require(storage["recoveredAfterFill"], "engine recovered after fill cleanup", checks)
    require(report["kernelRelease"].startswith("6.18.60-koala-f08-"),
            "pinned full-profile kernel release recorded", checks)
    required_features = {
        "CONFIG_CGROUPS", "CONFIG_CGROUP_BPF", "CONFIG_CGROUP_CPUACCT",
        "CONFIG_CFS_BANDWIDTH", "CONFIG_MEMCG", "CONFIG_CGROUP_PIDS",
        "CONFIG_NAMESPACES", "CONFIG_UTS_NS", "CONFIG_IPC_NS", "CONFIG_PID_NS",
        "CONFIG_NET_NS", "CONFIG_SECCOMP", "CONFIG_SECCOMP_FILTER", "CONFIG_VETH",
        "CONFIG_BRIDGE", "CONFIG_BRIDGE_NETFILTER", "CONFIG_NETFILTER",
        "CONFIG_NF_CONNTRACK", "CONFIG_NF_NAT", "CONFIG_NF_TABLES",
        "CONFIG_NFT_NAT", "CONFIG_NFT_MASQ", "CONFIG_IP_NF_IPTABLES",
        "CONFIG_OVERLAY_FS", "CONFIG_EXT4_FS",
        "CONFIG_VIRTIO_BLK", "CONFIG_VIRTIO_NET", "CONFIG_VSOCKETS",
        "CONFIG_VIRTIO_VSOCKETS", "CONFIG_VIRTIO_BALLOON",
    }
    features = report["kernelFeatures"]
    require(required_features <= set(features), "kernel feature matrix complete", checks)
    require(all(features[key] in ("y", "m") for key in required_features),
            "required kernel features enabled", checks)
    packages = report["packageVersions"]
    expected_packages = {
        "systemd": "255.4-1ubuntu8.17",
        "docker-ce": "5:29.8.2-1~ubuntu.24.04~noble",
        "docker-ce-cli": "5:29.8.2-1~ubuntu.24.04~noble",
        "containerd.io": "2.3.6-1~ubuntu.24.04~noble",
        "docker-buildx-plugin": "0.37.1-1~ubuntu.24.04~noble",
    }
    require(packages == expected_packages, "pinned guest package versions recorded", checks)
    require(len(report["manifestSHA256"]) == 64, "manifest digest recorded", checks)
    require(len(report["helperSHA256"]) == 64, "helper digest recorded", checks)
    require((root / "routes.txt").is_file(), "host route snapshot retained", checks)
    for name in expected_boots:
        require((root / name / "boot.log").is_file(), f"{name} serial log retained", checks)
        require((root / name / "helper-events.jsonl").is_file(), f"{name} helper events retained", checks)
    print(json.dumps({"status": "passed", "count": len(checks), "checks": checks}, indent=2))


if __name__ == "__main__":
    main()
