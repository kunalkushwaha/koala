import Foundation
import Testing
@testable import KoalaJobs

// W17: the stats view's `usage` and `guest` sections keep their sources
// apart and say why a figure is missing.

@Test func hostUsageKeepsEachFigureWithItsSource() {
    let usage = HostUsage(
        processes: [ProcessUsage(role: .worker, footprintBytes: 40, cpuNanoseconds: 7),
                    ProcessUsage(role: .networkHelper, footprintBytes: 2, cpuNanoseconds: 3)],
        disks: [DiskUsage(role: .writable, name: nil, logicalBytes: 100, allocatedBytes: 10),
                DiskUsage(role: .volume, name: "data", logicalBytes: 50, allocatedBytes: 5)],
        network: NetworkUsage(activeFlows: 1, openedFlows: 4, closedFlows: 3, deniedFlows: 2,
                              guestSentBytes: 11, guestReceivedBytes: 22, guestSentPackets: 1, guestReceivedPackets: 2))
    let json = usage.json
    #expect(json["provenance"] as? String == "host-observed")
    let processes = json["processes"] as? [String: Any] ?? [:]
    #expect(processes["available"] as? Bool == true)
    #expect(processes["footprintBytes"] as? Int64 == 42 && processes["cpuNanoseconds"] as? Int64 == 10)
    #expect((processes["members"] as? [[String: Any]])?.map { $0["role"] as? String } == ["worker", "network-helper"])
    #expect(processes["excludes"] as? String == HostUsage.processesExclude)
    let disks = json["disks"] as? [[String: Any]] ?? []
    #expect(disks.count == 2 && disks[0]["name"] == nil && disks[1]["name"] as? String == "data")
    let network = json["network"] as? [String: Any] ?? [:]
    #expect(network["available"] as? Bool == true && network["deniedFlows"] as? Int64 == 2)
    #expect(network["guestSentBytes"] as? Int64 == 11 && network["guestReceivedBytes"] as? Int64 == 22)
    #expect(JSONSerialization.isValidJSONObject(json))
}

@Test func missingHostFiguresCarryTheirReason() {
    let json = HostUsage(processes: [], processesUnavailable: "not measured on this host yet", disks: [],
                         network: nil, networkUnavailable: "no network session").json
    let processes = json["processes"] as? [String: Any] ?? [:]
    #expect(processes["available"] as? Bool == false && processes["reason"] as? String == "not measured on this host yet")
    #expect(processes["members"] == nil && processes["footprintBytes"] == nil)
    let network = json["network"] as? [String: Any] ?? [:]
    #expect(network["available"] as? Bool == false && network["reason"] as? String == "no network session")
}

@Test func guestFiguresAreMarkedUntrusted() {
    let now = Date()
    let reported = GuestUsage(reason: nil, memoryBytes: 5, memoryLimitBytes: nil, cpuMicroseconds: 6, processes: 7,
                              sampledAt: now).json
    #expect(reported["available"] as? Bool == true && reported["trusted"] as? Bool == false)
    #expect(reported["provenance"] as? String == "guest-reported")
    #expect(reported["memoryLimitBytes"] == nil && reported["processes"] as? Int64 == 7)
    let silent = GuestUsage(reason: "the guest did not answer in time", memoryBytes: nil, memoryLimitBytes: nil,
                            cpuMicroseconds: nil, processes: nil, sampledAt: now).json
    #expect(silent["available"] as? Bool == false && silent["reason"] as? String == "the guest did not answer in time")
    #expect(silent["memoryBytes"] == nil && silent["trusted"] as? Bool == false)
}

// L12A: the VM's own processes (Linux) are their own section; macOS has none.
@Test func theVMsOwnFiguresAreTheirOwnSection() {
    let measured = HostUsage(
        processes: [ProcessUsage(role: .worker, footprintBytes: 40, cpuNanoseconds: 7),
                    ProcessUsage(role: .networkDevice, footprintBytes: 2, cpuNanoseconds: 3)],
        disks: [], network: nil,
        vm: [VMProcessUsage(role: .hypervisor, memoryBytes: 1000, cpuNanoseconds: 90),
             VMProcessUsage(role: .fileShare, memoryBytes: 5, cpuNanoseconds: 1)]).json
    let vm = measured["vm"] as? [String: Any] ?? [:]
    #expect(vm["available"] as? Bool == true)
    #expect(vm["memoryBytes"] as? Int64 == 1005 && vm["cpuNanoseconds"] as? Int64 == 91)
    #expect((vm["members"] as? [[String: Any]])?.map { $0["role"] as? String } == ["hypervisor", "file-share"])
    let processes = measured["processes"] as? [String: Any] ?? [:]
    #expect((processes["members"] as? [[String: Any]])?.map { $0["role"] as? String } == ["worker", "network-device"])
    #expect(JSONSerialization.isValidJSONObject(measured))

    let missing = HostUsage(processes: [], processesUnavailable: "no process could be measured", disks: [],
                            network: nil, vm: [], vmUnavailable: "no process could be measured").json
    #expect((missing["vm"] as? [String: Any])?["available"] as? Bool == false)
    #expect((missing["vm"] as? [String: Any])?["reason"] as? String == "no process could be measured")
    #expect((missing["vm"] as? [String: Any])?["memoryBytes"] == nil)

    // macOS: no section, as before W17's user decision.
    let mac = HostUsage(processes: [], disks: [], network: nil).json
    #expect(mac["vm"] == nil)
}

@Test func theExcludedFiguresAreNamedForThisHost() {
    #if canImport(Darwin)
    #expect(HostUsage.processesExclude == "the VM's own memory and CPU (Apple's Virtualization process)")
    #else
    #expect(HostUsage.processesExclude == "the VM's own memory and CPU (Cloud Hypervisor and virtiofsd; see vm)")
    #endif
}
