import Foundation
import Testing
@testable import KoalaClient

// W17: `koala stats` text, pinned exactly. Figures come from two samples of
// the API's views; the CLI derives the guest's CPU percentage.

private let utcZone = TimeZone(identifier: "UTC")!

private func view(
    name: String = "web", run: String = "run-1", sampledAt: String = "2026-10-28T01:00:00.000Z",
    cpuMicroseconds: Int64 = 2_500_000, guestAvailable: Bool = true
) -> [String: Any] {
    var guest: [String: Any] = ["available": guestAvailable, "provenance": "guest-reported", "trusted": false,
                                "sampledAt": sampledAt]
    if guestAvailable {
        guest["memoryBytes"] = 222_298_112; guest["cpuMicroseconds"] = cpuMicroseconds; guest["processes"] = 7
    } else {
        guest["reason"] = "the guest did not answer in time"
    }
    return [
        "vmId": "vm-\(name)", "name": name, "observedState": "Running", "currentRunId": run,
        "provenance": "manager-reservations", "sampledAt": sampledAt,
        "host": ["mode": "environment", "startedAt": "2026-10-28T00:59:00.000Z", "guestMemoryBytes": 2_147_483_648,
                 "hostOverheadBytes": 201_326_592, "diskGrowthBytes": 1_073_741_824],
        "usage": [
            "provenance": "host-observed",
            "processes": ["available": true, "footprintBytes": 50_331_648, "cpuNanoseconds": 1_300_000_000,
                          "members": [["role": "worker"], ["role": "network-helper"]],
                          "excludes": "the VM's own memory and CPU (Apple's Virtualization process)"],
            "disks": [["role": "writable", "logicalBytes": 8_589_934_592, "allocatedBytes": 327_155_712],
                      ["role": "volume", "name": "data", "logicalBytes": 1_073_741_824, "allocatedBytes": 41_943_040]],
            "network": ["available": true, "activeFlows": 3, "openedFlows": 12, "closedFlows": 9, "deniedFlows": 4,
                        "guestSentBytes": 348_160, "guestReceivedBytes": 1_258_291, "guestSentPackets": 900,
                        "guestReceivedPackets": 1200],
        ] as [String: Any],
        "guest": guest,
    ]
}

@Test func statsTableShowsEveryRunningVMWithItsSources() {
    let before: [String: Any] = ["vms": [view(cpuMicroseconds: 2_500_000), view(name: "build", run: "run-2")]]
    let after: [String: Any] = ["vms": [
        view(sampledAt: "2026-10-28T01:00:01.000Z", cpuMicroseconds: 2_541_000),
        view(name: "build", run: "run-2", sampledAt: "2026-10-28T01:00:01.000Z", guestAvailable: false),
    ]]
    #expect(StatsRenderer.table(previous: before, current: after) == [
        "NAME   CPU %  MEMORY           PIDS  DISK     NET I/O",
        "web    4.1%   212 MiB / 2 GiB  7     312 MiB  1.2 MiB / 340 KiB",
        "build  -      -                -     312 MiB  1.2 MiB / 340 KiB",
        "CPU %, MEMORY and PIDS are reported by each guest (not verified); DISK and NET I/O by the host.",
    ])
}

@Test func statsTableWithoutAPreviousSampleOrRunningVMs() {
    #expect(StatsRenderer.table(previous: nil, current: ["vms": []]) == ["No running VMs."])
    let lines = StatsRenderer.table(previous: nil, current: ["vms": [view()]])
    #expect(lines[1] == "web   -      212 MiB / 2 GiB  7     312 MiB  1.2 MiB / 340 KiB")
    // A new run (the VM restarted between samples) has no rate either.
    let restarted = StatsRenderer.table(previous: ["vms": [view(run: "old")]], current: ["vms": [
        view(sampledAt: "2026-10-28T01:00:01.000Z", cpuMicroseconds: 9_000_000)]])
    #expect(restarted[1].hasPrefix("web   -  "))
}

@Test func statsDetailsShowUsageBesideTheReservations() {
    let lines = InspectRenderer.stats(
        view(sampledAt: "2026-10-28T01:00:01.000Z", cpuMicroseconds: 2_541_000),
        previous: view(), zone: utcZone)
    #expect(lines == [
        "web (vm-web)",
        "  state      Running, run run-1",
        "  started    2026-10-28 00:59:00 GMT",
        "  memory     2 GiB for the guest, plus 192 MiB host overhead, reserved by the manager",
        "  disk       1 GiB for growth, reserved by the manager",
        "  disk used  312 MiB allocated of 8 GiB (writable; shares blocks with the image)",
        "  volumes    data: 40 MiB allocated of 1 GiB",
        "  network    1.2 MiB received, 340 KiB sent; 12 connections (3 open), 4 blocked",
        "  koala      48 MiB memory, 1.3 s CPU, used by the worker and koala-net",
        "             (the VM's own memory and CPU are not included)",
        "  guest      212 MiB memory, 2.5 s CPU (4.1%), 7 processes",
        "             reported by the guest, not verified",
        "  sampled    2026-10-28 01:00:01 GMT",
    ])
    #expect(lines.allSatisfy { $0.count <= 100 })
}

@Test func statsDetailsSayWhatIsMissingAndWhy() {
    var current = view(guestAvailable: false)
    var usage = current["usage"] as! [String: Any]
    usage["processes"] = ["available": false, "reason": "not measured on this host yet"]
    usage["network"] = ["available": false, "reason": "no network session"]
    current["usage"] = usage
    let lines = InspectRenderer.stats(current, zone: utcZone)
    #expect(lines.contains("  network    not measured (no network session)"))
    #expect(lines.contains("  koala      not measured (not measured on this host yet)"))
    #expect(lines.contains("  guest      no figures from inside the guest (the guest did not answer in time)"))
}

@Test func statsTextEscapesNamesFromTheManager() {
    var hostile = view(name: "evil\u{1b}[2J")
    var usage = hostile["usage"] as! [String: Any]
    usage["disks"] = [["role": "volume", "name": "v\u{9b}2J", "logicalBytes": 1, "allocatedBytes": 1]]
    hostile["usage"] = usage
    let text = (StatsRenderer.table(previous: nil, current: ["vms": [hostile]])
        + InspectRenderer.stats(hostile, zone: utcZone)).joined(separator: "\n")
    #expect(!text.unicodeScalars.contains { $0 == "\u{1b}" || $0 == "\u{9b}" })
}

@Test func statsTableShortensLongNamesWithinTheWidth() {
    let long = String(repeating: "n", count: 63)
    let lines = StatsRenderer.table(previous: nil, current: ["vms": [view(name: long)]])
    #expect(lines[1].hasPrefix(String(repeating: "n", count: 23) + "…"))
    #expect(lines.allSatisfy { $0.count <= 100 })
}

@Test func guestCPUPercentNeedsTheSameRunAndTime() {
    let later = view(sampledAt: "2026-10-28T01:00:02.000Z", cpuMicroseconds: 4_500_000)
    #expect(StatsRenderer.cpuPercent(previous: view(), current: later) == 100)
    #expect(StatsRenderer.cpuPercent(previous: nil, current: later) == nil)
    // Counters going backwards (a reset) and a zero interval give no rate.
    #expect(StatsRenderer.cpuPercent(previous: later, current: view()) == nil)
    #expect(StatsRenderer.cpuPercent(previous: view(), current: view()) == nil)
}

// L12A: on Linux the host measures the VM itself; the `vm` line follows
// Koala's processes, with its CPU % from two samples of the same run.
private func linuxView(sampledAt: String = "2026-10-28T01:00:00.000Z", vmCPU: Int64 = 9_100_000_000,
                       vm: [String: Any]? = nil) -> [String: Any] {
    var current = view(sampledAt: sampledAt)
    var usage = current["usage"] as! [String: Any]
    usage["processes"] = ["available": true, "footprintBytes": 50_536_448, "cpuNanoseconds": 1_300_000_000,
                          "members": [["role": "worker"], ["role": "network-device"], ["role": "network-helper"]],
                          "excludes": "the VM's own memory and CPU (Cloud Hypervisor and virtiofsd; see vm)"]
    usage["vm"] = vm ?? ["available": true, "memoryBytes": 3_677_405_184, "cpuNanoseconds": vmCPU,
                         "members": [["role": "hypervisor"], ["role": "file-share"]]]
    current["usage"] = usage
    return current
}

@Test func statsDetailsShowTheVMsOwnFiguresOnLinux() {
    let lines = InspectRenderer.stats(
        linuxView(sampledAt: "2026-10-28T01:00:02.000Z", vmCPU: 11_040_000_000),
        previous: linuxView(), zone: utcZone)
    #expect(Array(lines[8...11]) == [
        "  koala      48.2 MiB memory, 1.3 s CPU, used by the worker and koala-net",
        "             (the VM's own memory and CPU are not included)",
        "  vm         3.4 GiB memory, 11.0 s CPU (97.0%)",
        "             Cloud Hypervisor and virtiofsd, measured by the host",
    ])
    #expect(lines.allSatisfy { $0.count <= 100 })
    // Without a previous sample, no rate.
    #expect(InspectRenderer.stats(linuxView(), zone: utcZone).contains("  vm         3.4 GiB memory, 9.1 s CPU"))
}

@Test func statsDetailsSayWhenTheVMIsNotMeasured() {
    let lines = InspectRenderer.stats(
        linuxView(vm: ["available": false, "reason": "no process could be measured"]), zone: utcZone)
    #expect(lines.contains("  vm         not measured (no process could be measured)"))
    let other = InspectRenderer.stats(linuxView(vm: [
        "available": true, "memoryBytes": 1_048_576, "cpuNanoseconds": 0,
        "members": [["role": "hypervisor"], ["role": "file-share"], ["role": "other"]]]), zone: utcZone)
    #expect(other.contains("             Cloud Hypervisor, virtiofsd and other processes, measured by the host"))
}

@Test func macOSDetailsHaveNoVMLine() {
    #expect(!InspectRenderer.stats(view(), zone: utcZone).contains { $0.hasPrefix("  vm ") })
}

@Test func vmCPUPercentNeedsTheSameRun() {
    let later = linuxView(sampledAt: "2026-10-28T01:00:02.000Z", vmCPU: 11_100_000_000)
    #expect(StatsRenderer.vmCPUPercent(previous: linuxView(), current: later) == 100)
    var other = linuxView()
    other["currentRunId"] = "run-0"
    #expect(StatsRenderer.vmCPUPercent(previous: other, current: later) == nil)
    #expect(StatsRenderer.vmCPUPercent(previous: later, current: linuxView()) == nil)
}
