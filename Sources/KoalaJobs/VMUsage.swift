// W17: what a live run uses, as the host observes it (W17A, W17C) and as
// the guest reports it (W17B). The manager keeps no state between samples:
// every figure is cumulative or current, and the CLI derives rates.
import Foundation
import KoalaCore

/// One of Koala's host processes serving a run.
public struct ProcessUsage: Equatable, Sendable {
    public enum Role: String, Sendable { case worker, networkHelper = "network-helper" }
    public let role: Role
    public let footprintBytes: Int64
    public let cpuNanoseconds: Int64
    public init(role: Role, footprintBytes: Int64, cpuNanoseconds: Int64) {
        self.role = role; self.footprintBytes = footprintBytes; self.cpuNanoseconds = cpuNanoseconds
    }
}

/// A disk file of the VM (its writable disk, or an attached volume): its logical size and the blocks allocated to it.
public struct DiskUsage: Equatable, Sendable {
    public enum Role: String, Sendable { case writable, volume }
    public let role: Role
    public let name: String?
    public let logicalBytes: Int64
    public let allocatedBytes: Int64
    public init(role: Role, name: String?, logicalBytes: Int64, allocatedBytes: Int64) {
        self.role = role; self.name = name
        self.logicalBytes = logicalBytes; self.allocatedBytes = allocatedBytes
    }
}

/// The run's network session counters (koala-net).
public struct NetworkUsage: Equatable, Sendable {
    public let activeFlows: Int64
    public let openedFlows: Int64
    public let closedFlows: Int64
    public let deniedFlows: Int64
    /// W17C: the guest NIC's totals counted by koala-net.
    public let guestSentBytes: Int64
    public let guestReceivedBytes: Int64
    public let guestSentPackets: Int64
    public let guestReceivedPackets: Int64
    public init(
        activeFlows: Int64, openedFlows: Int64, closedFlows: Int64, deniedFlows: Int64,
        guestSentBytes: Int64 = 0, guestReceivedBytes: Int64 = 0, guestSentPackets: Int64 = 0,
        guestReceivedPackets: Int64 = 0
    ) {
        self.activeFlows = activeFlows; self.openedFlows = openedFlows
        self.closedFlows = closedFlows; self.deniedFlows = deniedFlows
        self.guestSentBytes = guestSentBytes; self.guestReceivedBytes = guestReceivedBytes
        self.guestSentPackets = guestSentPackets; self.guestReceivedPackets = guestReceivedPackets
    }
}

/// What the host observes for one live run. A nil section carries the
/// reason it is missing.
public struct HostUsage: Equatable, Sendable {
    public let processes: [ProcessUsage]
    public let processesUnavailable: String?
    public let disks: [DiskUsage]
    public let network: NetworkUsage?
    public let networkUnavailable: String?
    public init(
        processes: [ProcessUsage], processesUnavailable: String? = nil, disks: [DiskUsage],
        network: NetworkUsage?, networkUnavailable: String? = nil
    ) {
        self.processes = processes; self.processesUnavailable = processesUnavailable
        self.disks = disks; self.network = network; self.networkUnavailable = networkUnavailable
    }

    /// What the process figures leave out, said wherever they are shown: the
    /// process that holds the guest's memory and runs its CPUs.
    #if canImport(Darwin)
    public static let processesExclude = "the VM's own memory and CPU (Apple's Virtualization process)"
    #else
    public static let processesExclude = "the VM's own memory and CPU (the Cloud Hypervisor process)"
    #endif

    var json: [String: Any] {
        var processes: [String: Any] = ["available": !self.processes.isEmpty, "excludes": Self.processesExclude]
        if self.processes.isEmpty {
            processes["reason"] = processesUnavailable ?? "no process could be measured"
        } else {
            processes["footprintBytes"] = self.processes.reduce(Int64(0)) { $0 &+ $1.footprintBytes }
            processes["cpuNanoseconds"] = self.processes.reduce(Int64(0)) { $0 &+ $1.cpuNanoseconds }
            processes["members"] = self.processes.map {
                ["role": $0.role.rawValue, "footprintBytes": $0.footprintBytes,
                 "cpuNanoseconds": $0.cpuNanoseconds] as [String: Any]
            }
        }
        let network: [String: Any] = self.network.map {
            ["available": true, "activeFlows": $0.activeFlows, "openedFlows": $0.openedFlows,
             "closedFlows": $0.closedFlows, "deniedFlows": $0.deniedFlows,
             "guestSentBytes": $0.guestSentBytes, "guestReceivedBytes": $0.guestReceivedBytes,
             "guestSentPackets": $0.guestSentPackets, "guestReceivedPackets": $0.guestReceivedPackets]
        } ?? ["available": false, "reason": networkUnavailable ?? "no network"]
        return [
            "provenance": "host-observed", "processes": processes, "network": network,
            "disks": disks.map { disk -> [String: Any] in
                var object: [String: Any] = ["role": disk.role.rawValue, "logicalBytes": disk.logicalBytes,
                                             "allocatedBytes": disk.allocatedBytes]
                if let name = disk.name { object["name"] = name }
                return object
            },
        ]
    }
}

/// W17B: the workload's figures as the guest reports them: untrusted.
public struct GuestUsage: Equatable, Sendable {
    public let reason: String?
    public let memoryBytes: Int64?
    public let memoryLimitBytes: Int64?
    public let cpuMicroseconds: Int64?
    public let processes: Int64?
    public let sampledAt: Date

    public init(reason: String?, memoryBytes: Int64?, memoryLimitBytes: Int64?, cpuMicroseconds: Int64?,
                processes: Int64?, sampledAt: Date) {
        self.reason = reason; self.memoryBytes = memoryBytes; self.memoryLimitBytes = memoryLimitBytes
        self.cpuMicroseconds = cpuMicroseconds; self.processes = processes; self.sampledAt = sampledAt
    }

    /// Available only with every figure present.
    var json: [String: Any] {
        var object: [String: Any] = ["provenance": "guest-reported", "trusted": false,
                                     "scope": "the workload's cgroup"]
        if let memoryBytes, let cpuMicroseconds, let processes {
            object["available"] = true
            object["memoryBytes"] = memoryBytes; object["cpuMicroseconds"] = cpuMicroseconds
            object["processes"] = processes
            if let memoryLimitBytes { object["memoryLimitBytes"] = memoryLimitBytes }
        } else {
            object["available"] = false
            object["reason"] = reason ?? "the guest gave no figures"
        }
        return object
    }
}

/// One live run's host and guest figures, taken together.
struct VMUsageSample: Sendable {
    let host: HostUsage
    let guest: GuestUsage
}

/// W17A: the daemon's measurements of a live run, kept out of KoalaJobs so
/// the service stays testable without processes, disks, helpers or guests.
public protocol VMUsageSampling: Sendable {
    func host(vm: VMSnapshot, run: RunSnapshot) async -> HostUsage
    /// W17B: what the run's guest reports.
    func guest(run: RunSnapshot) async -> GuestUsage
}
