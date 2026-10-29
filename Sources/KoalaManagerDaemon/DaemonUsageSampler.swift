// W17A: what a live run uses, as this host observes it: Koala's own
// processes for the run, the disk files it leases and its network session's
// counters.
import Foundation
import KoalaCore
import KoalaJobs
import KoalaNetwork
import KoalaResources
import KoalaRuntime
import KoalaStorage

struct DaemonUsageSampler: VMUsageSampling {
    let state: StateStore
    let storage: DiskStorageService
    let network: DaemonNetworkSessions
    let runtime: ProductionRuntimeInspector

    func guest(run: RunSnapshot) async -> GuestUsage {
        let reported = await runtime.statistics(runID: run.id)
        return GuestUsage(
            reason: reported.reason, memoryBytes: reported.memoryBytes, memoryLimitBytes: reported.memoryLimitBytes,
            cpuMicroseconds: reported.cpuMicroseconds, processes: reported.processes, sampledAt: Date())
    }

    func host(vm: VMSnapshot, run: RunSnapshot) async -> HostUsage {
        let observation = await network.observation(runID: run.id)
        let helper = observation.flatMap { $0.helperAlive ? $0.helperPID : nil }
        let measured = Self.processes(run: run, helperPID: helper)
        var disks: [DiskUsage] = []
        let owned = ((try? await state.disks()) ?? []).filter {
            $0.kind == .writable ? $0.vmID == vm.id : $0.attachments.contains { $0.vmID == vm.id }
        }
        for disk in owned {
            guard let usage = storage.usage(of: disk) else { continue }
            disks.append(DiskUsage(
                role: disk.kind == .writable ? .writable : .volume,
                name: disk.kind == .volume ? disk.name : nil,
                logicalBytes: usage.logicalBytes, allocatedBytes: usage.allocatedBytes))
        }
        disks.sort { ($0.role == .writable ? 0 : 1, $0.name ?? "") < ($1.role == .writable ? 0 : 1, $1.name ?? "") }
        return HostUsage(
            processes: measured.koala, processesUnavailable: measured.koala.isEmpty ? measured.reason : nil,
            disks: disks, network: observation.map(Self.network), networkUnavailable: "no network session",
            vm: measured.vm, vmUnavailable: measured.vm?.isEmpty == true ? measured.reason : nil)
    }

    static func network(_ observation: NetworkSessionObservation) -> NetworkUsage {
        NetworkUsage(
            activeFlows: Int64(observation.activeFlows),
            openedFlows: Int64(clamping: observation.openedFlows),
            closedFlows: Int64(clamping: observation.closedFlows),
            deniedFlows: Int64(clamping: observation.denialEvents),
            guestSentBytes: Int64(clamping: observation.counters.guestSentBytes),
            guestReceivedBytes: Int64(clamping: observation.counters.guestReceivedBytes),
            guestSentPackets: Int64(clamping: observation.counters.guestSentPackets),
            guestReceivedPackets: Int64(clamping: observation.counters.guestReceivedPackets))
    }

    /// Koala's processes for the run and, on Linux, the VM's own (`nil` on
    /// macOS), with the reason when none could be measured.
    struct MeasuredProcesses {
        let koala: [ProcessUsage]
        let vm: [VMProcessUsage]?
        let reason: String
    }

    /// The worker (by the PID and start identity its run recorded) and
    /// koala-net. A process whose start identity doesn't match is not
    /// measured: its PID now belongs to something else.
    static func processes(run: RunSnapshot, helperPID: Int32?) -> MeasuredProcesses {
        #if canImport(Darwin)
        let sampler = DarwinResourceSampler()
        var result: [ProcessUsage] = []
        if let pid = run.ownerPID, let recorded = run.ownerStartIdentity.flatMap({ workerIdentity(pid: pid, $0) }),
           let usage = measure(sampler, recorded, role: .worker) {
            result.append(usage)
        }
        if let helperPID, let identity = try? sampler.processIdentity(pid: helperPID),
           let usage = measure(sampler, identity, role: .networkHelper) {
            result.append(usage)
        }
        return MeasuredProcesses(koala: result, vm: nil, reason: "no process could be measured")
        #else
        return linuxProcesses(LinuxProcessSampler(), run: run, helperPID: helperPID, manager: getpid())
        #endif
    }

    #if os(Linux)
    /// L12A: the run's tree under its owner (`koala-confine`, then the
    /// worker and its children), split into Koala's and the VM's, and the
    /// session helper while it is this manager's child.
    static func linuxProcesses(
        _ sampler: LinuxProcessSampler, run: RunSnapshot, helperPID: Int32?, manager: Int32
    ) -> MeasuredProcesses {
        var koala: [ProcessUsage] = []
        var vm: [VMProcessUsage] = []
        if let pid = run.ownerPID, let identity = run.ownerStartIdentity,
           let tree = sampler.run(ownerPID: pid, ownerStartIdentity: identity) {
            koala += tree.koala.compactMap { member in
                ProcessUsage.Role(rawValue: member.role).map {
                    ProcessUsage(role: $0, footprintBytes: member.memoryBytes, cpuNanoseconds: member.cpuNanoseconds)
                }
            }
            vm = tree.vm.compactMap { member in
                VMProcessUsage.Role(rawValue: member.role).map {
                    VMProcessUsage(role: $0, memoryBytes: member.memoryBytes, cpuNanoseconds: member.cpuNanoseconds)
                }
            }
        }
        if let helperPID, let member = sampler.child(helperPID, of: manager, role: "network-helper") {
            koala.append(ProcessUsage(
                role: .networkHelper, footprintBytes: member.memoryBytes, cpuNanoseconds: member.cpuNanoseconds))
        }
        return MeasuredProcesses(koala: koala, vm: vm, reason: "no process could be measured")
    }
    #endif

    /// The run record's `ownerStartIdentity` is `seconds:microseconds`.
    static func workerIdentity(pid: Int32, _ text: String) -> ProcessIdentity? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard pid > 0, parts.count == 2, let seconds = UInt64(parts[0]),
              let microseconds = UInt64(parts[1]) else { return nil }
        return ProcessIdentity(pid: pid, startSeconds: seconds, startMicroseconds: microseconds)
    }

    #if canImport(Darwin)
    static func measure(_ sampler: DarwinResourceSampler, _ identity: ProcessIdentity, role: ProcessUsage.Role) -> ProcessUsage? {
        let metrics = sampler.processMetrics(identity: identity, source: role.rawValue)
        guard let footprint = metrics.physicalFootprint.value, let user = metrics.userCPUTime.value,
              let system = metrics.systemCPUTime.value else { return nil }
        return ProcessUsage(role: role, footprintBytes: footprint, cpuNanoseconds: user &+ system)
    }
    #endif
}
