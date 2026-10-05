import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaManager
import KoalaNetwork

/// S01B2A: per-run network sessions over the dedicated helper. The manager
/// owns every helper; a worker receives only its run's packet endpoint.
actor DaemonNetworkSessions: RunNetworkSessions {
    private let provider: DedicatedNetworkSessionProvider?
    private var sessions: [String: NetworkSessionHandle] = [:]
    private var failed: Set<String> = []
    /// S01B2B: receives `network.attached` at activation.
    private var audit: (@Sendable (AuditEventInput) async -> Void)?

    static let guest = NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee")
    static let gateway = NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd")
    static let quotas = NetworkQuotas(maxFlows: 256, maxPendingDials: 32)

    init(helper: URL?, diagnosticsRoot: URL) throws {
        provider = try helper.map {
            try DedicatedNetworkSessionProvider(
                helper: $0, diagnosticsRoot: diagnosticsRoot,
                limits: NetworkProviderLimits(
                    maxSessions: 64, maxAggregateFlows: 64 * 256, maxAggregatePendingDials: 64 * 32,
                    maxAggregateSocketBytes: 64 * 2 * (5 << 20), maxAggregateDescriptors: 64 * 5))
        }
    }

    /// Installed once the log spool is open, before the API serves.
    func setAudit(_ sink: @escaping @Sendable (AuditEventInput) async -> Void) { audit = sink }

    func open(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot) async throws
        -> RunNetworkAttachment? {
        let network: VMNetwork
        do {
            network = try ConfigurationParser.validateVMSpec(Data(spec.normalizedJSON.utf8)).spec.network
        } catch {
            throw RunNetworkError.policyInvalid(pointer: "/network", reason: "the stored spec does not validate")
        }
        guard let provider else {
            // Requested authority is never silently dropped.
            guard network.allow.isEmpty, network.publish.isEmpty else {
                throw RunNetworkError.unavailable("no network helper is configured")
            }
            return nil
        }
        let routes = HostRouteSnapshot.current()
        let policy: CompiledNetworkPolicy
        do {
            policy = try NetworkPolicyCompiler.compile(network, routes: routes)
        } catch let error as NetworkPolicyError {
            throw RunNetworkError.policyInvalid(pointer: error.pointer, reason: error.reason)
        }
        guard spec.generation > 0 else { throw RunNetworkError.unavailable("spec generation") }
        let activation = policy.activation(
            vmId: vm.id, runId: run.id, specGeneration: UInt64(spec.generation), routes: routes,
            guest: Self.guest, gateway: Self.gateway, quotas: Self.quotas)
        do {
            let opened = try await provider.openSession(activation)
            sessions[run.id] = opened.handle
            let active = try await provider.activate(opened.handle)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let published = String(decoding: try encoder.encode(active.published), as: UTF8.self)
            // The digest covers every published address, scope and port request.
            if let audit, let event = try? AuditEventInput(
                kind: .networkAttached, vmID: vm.id, runID: run.id,
                grantDigest: policy.digest, count: Int64(active.published.count)) {
                await audit(event)
            }
            return RunNetworkAttachment(packet: opened.packetEndpoint.fileHandle,
                                        policyDigest: policy.digest, publishedJSON: published)
        } catch {
            await close(runID: run.id)
            if error is CancellationError { throw error }
            throw RunNetworkError.unavailable(String(describing: error))
        }
    }

    func close(runID: String) async {
        failed.remove(runID)
        guard let handle = sessions.removeValue(forKey: runID), let provider else { return }
        try? await provider.closeSession(handle)
    }

    func failedRuns() async -> [String] {
        guard let provider else { return [] }
        for (runID, handle) in sessions where !failed.contains(runID) {
            // Observing drains the helper's events, so its writer never stalls.
            let observation = try? await provider.observe(handle)
            // The session may have been closed while this observe waited.
            guard sessions[runID] == handle else { continue }
            if observation == nil || observation?.phase == .failed || observation?.helperAlive == false {
                failed.insert(runID)
            }
        }
        return Array(failed)
    }

    func hasSession(runID: String) async -> Bool {
        sessions[runID] != nil && !failed.contains(runID)
    }
}

/// A one-shot view of the host's interfaces (S01C makes it live).
enum HostRouteSnapshot {
    static func current() -> NetworkRouteSnapshot {
        var hosts: Set<String> = [], networks: Set<String> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            var cursor = list
            while let entry = cursor {
                defer { cursor = entry.pointee.ifa_next }
                guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                      let mask = entry.pointee.ifa_netmask else { continue }
                let host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                // Loopback and link-local are already never reachable.
                if host >> 24 == 127 || host >> 16 == 0xA9FE { continue }
                hosts.insert("\(format(host))/32")
                let length = bits.nonzeroBitCount
                if length >= 8 && length < 32 { networks.insert("\(format(host & bits))/\(length)") }
            }
            freeifaddrs(list)
        }
        return NetworkRouteSnapshot(
            routeRevision: 1, prohibitedPrefixes: networks.sorted(),
            protectedPrefixes: ["192.168.127.0/24"], hostPrefixes: hosts.sorted())
    }

    private static func format(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xff) }.joined(separator: ".")
    }
}
