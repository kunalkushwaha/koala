import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaManager
import KoalaNetwork

/// S01B2A: per-run network sessions over the dedicated helper. The manager
/// owns every helper; a worker receives only its run's packet endpoint.
/// S01C1: route transitions are applied by the `NetworkSessionTable`.
actor DaemonNetworkSessions: RunNetworkSessions {
    private let table: NetworkSessionTable?
    /// S01B2B: receives `network.attached` at activation.
    private var audit: (@Sendable (AuditEventInput) async -> Void)?
    /// B01A2b: koala-broker, when configured; started on first use.
    let broker: BrokerSupervisor?

    init(helper: URL?, diagnosticsRoot: URL, routes: NetworkRouteSnapshot,
         broker: BrokerHostConfiguration? = nil) throws {
        self.broker = broker.map { BrokerSupervisor(configuration: $0) }
        table = try helper.map {
            NetworkSessionTable(
                provider: try DedicatedNetworkSessionProvider(
                    helper: $0, diagnosticsRoot: diagnosticsRoot,
                    limits: NetworkProviderLimits(
                        maxSessions: 64, maxAggregateFlows: 64 * 256, maxAggregatePendingDials: 64 * 32,
                        maxAggregateSocketBytes: 64 * 2 * (5 << 20), maxAggregateDescriptors: 64 * 5)),
                routes: routes)
        }
    }

    /// Installed once the log spool is open, before the API serves.
    func setAudit(_ sink: @escaping @Sendable (AuditEventInput) async -> Void) { audit = sink }

    func routeEvent(_ event: HostRouteEvent) async { await table?.routeEvent(event) }

    func open(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot) async throws
        -> RunNetworkAttachment? {
        let network: VMNetwork
        do {
            network = try ConfigurationParser.validateVMSpec(Data(spec.normalizedJSON.utf8)).spec.network
        } catch {
            throw RunNetworkError.policyInvalid(pointer: "/network", reason: "the stored spec does not validate")
        }
        guard let table else {
            // Requested authority is never silently dropped.
            guard network.allow.isEmpty, network.publish.isEmpty else {
                throw RunNetworkError.unavailable("no network helper is configured")
            }
            return nil
        }
        guard spec.generation > 0 else { throw RunNetworkError.unavailable("spec generation") }
        // B01A2b: broker grants attach to koala-broker before the helper
        // starts; the helper inherits its end of the run's channel as FD 5.
        let brokers: [NetworkBrokerGrant]
        do {
            brokers = try NetworkPolicyCompiler.compile(network, routes: NetworkRouteSnapshot(
                routeRevision: 1, prohibitedPrefixes: [], protectedPrefixes: [], hostPrefixes: [])).brokers
        } catch let error as NetworkPolicyError {
            throw RunNetworkError.policyInvalid(pointer: error.pointer, reason: error.reason)
        }
        var brokerChannel: Int32?
        if !brokers.isEmpty {
            guard let broker else { throw RunNetworkError.unavailable("no broker helper is configured") }
            do {
                brokerChannel = try await broker.attach(vmID: vm.id, runID: run.id, grants: brokers).helperEnd
            } catch let error as BrokerHostError {
                switch error {
                case .refused: throw RunNetworkError.grantRequired(error.description)
                case .unavailable(let reason): throw RunNetworkError.unavailable(reason)
                }
            }
        }
        // The provider duplicates the helper end; this copy is ours to close.
        defer { if let brokerChannel { Darwin.close(brokerChannel) } }
        let attachment: NetworkSessionAttachment
        do {
            attachment = try await table.open(
                vmID: vm.id, runID: run.id, specGeneration: UInt64(spec.generation), network: network,
                brokerChannel: brokerChannel)
        } catch NetworkSessionTableError.policyInvalid(let pointer, let reason) {
            await broker?.detach(runID: run.id)
            throw RunNetworkError.policyInvalid(pointer: pointer, reason: reason)
        } catch NetworkSessionTableError.unavailable(let reason) {
            await broker?.detach(runID: run.id)
            throw RunNetworkError.unavailable(reason)
        } catch {
            await broker?.detach(runID: run.id)
            throw error
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let published = String(decoding: try encoder.encode(attachment.published), as: UTF8.self)
        // The digest covers every published address, scope and port request.
        if let audit, let event = try? AuditEventInput(
            kind: .networkAttached, vmID: vm.id, runID: run.id,
            grantDigest: attachment.policyDigest, count: Int64(attachment.published.count)) {
            await audit(event)
        }
        return RunNetworkAttachment(packet: attachment.packet, policyDigest: attachment.policyDigest,
                                    publishedJSON: published)
    }

    func close(runID: String) async {
        await table?.close(runID: runID)
        await broker?.detach(runID: runID)
    }

    /// Also supervises koala-broker: a dead broker is restarted (with
    /// backoff) and every live run re-attached with its existing channel.
    func failedRuns() async -> [String] {
        if let broker {
            for runID in await broker.check() {
                // The broker refused a run it served before (its policy was
                // removed or disabled meanwhile): that run's grants stay
                // unavailable until it restarts.
                FileHandle.standardError.write(Data("[koala-manager] broker grants unavailable for run \(runID) after a broker restart\n".utf8))
            }
        }
        return await table?.failedRuns() ?? []
    }

    func brokerEnvironment(runID: String) async -> [String: String] {
        await broker?.environment(runID: runID) ?? [:]
    }

    func hasSession(runID: String) async -> Bool { await table?.hasSession(runID: runID) ?? false }
}
