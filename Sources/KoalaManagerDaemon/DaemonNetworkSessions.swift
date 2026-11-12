import KoalaSystem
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
    /// W08D3: the helper's denials, counted per run, reason and minute.
    private let denials: FlowDenialLedger
    private var denialWriter: Task<Void, Never>?
    /// C47 (#454 review, N1): the provider, for its diagnostics expiry.
    private let provider: DedicatedNetworkSessionProvider?

    init(helper: URL?, diagnosticsRoot: URL, routes: NetworkRouteSnapshot,
         broker: BrokerHostConfiguration? = nil, helperIdentifier: String? = nil) throws {
        self.broker = broker.map { BrokerSupervisor(configuration: $0) }
        let ledger = FlowDenialLedger()
        denials = ledger
        let provider = try helper.map {
            try DedicatedNetworkSessionProvider(
                helper: $0, diagnosticsRoot: diagnosticsRoot,
                limits: NetworkProviderLimits(
                    maxSessions: 64, maxAggregateFlows: 64 * 256, maxAggregatePendingDials: 64 * 32,
                    maxAggregateSocketBytes: 64 * 2 * (5 << 20), maxAggregateDescriptors: 64 * 5),
                helperIdentifier: helperIdentifier, denials: ledger)
        }
        self.provider = provider
        table = provider.map { NetworkSessionTable(provider: $0, routes: routes) }
    }

    /// C47 (#454 review, N1): kept helper stderr files expire after
    /// RETENTION while the manager runs, not only at its start.
    func expireDiagnostics(after retention: TimeInterval) async {
        await provider?.expireDiagnostics(after: retention)
    }

    /// Installed once the log spool is open, before the API serves. Also
    /// starts writing `flow.denied` rows (W08D3), once a second.
    func setAudit(_ sink: @escaping @Sendable (AuditEventInput) async -> Void) {
        audit = sink
        guard denialWriter == nil else { return }
        denialWriter = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.writeDenials()
            }
        }
    }

    /// W08D3: one `flow.denied` row per ledger record.
    private func writeDenials() async {
        guard let audit else { return }
        for record in denials.take() {
            guard let event = try? AuditEventInput(
                kind: .flowDenied, vmID: record.vmID, runID: record.runID,
                transition: record.transition, count: record.count) else { continue }
            await audit(event)
        }
    }

    func routeEvent(_ event: HostRouteEvent) async { await table?.routeEvent(event) }

    func open(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot) async throws
        -> RunNetworkAttachment? {
        try await openSession(vm: vm, run: run, spec: spec) { $0 }
    }

    /// C09F1: a new session for a live run whose session was lost with a
    /// previous manager. Each publication that asked for any port (0) asks
    /// for the port it had; if one is taken, all are bound as at a start.
    func reopen(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
                publishedJSON: String) async throws -> RunNetworkAttachment? {
        let recorded = (try? JSONDecoder().decode([NetworkPublishedPort].self, from: Data(publishedJSON.utf8))) ?? []
        do {
            return try await openSession(vm: vm, run: run, spec: spec) { network in
                VMNetwork(internet: network.internet, allow: network.allow, publish: network.publish.map { port in
                    guard port.hostPort == 0, let match = recorded.first(where: {
                        $0.protocolName.rawValue == port.protocol && Int($0.guestPort) == port.guestPort
                            && $0.scope.rawValue == port.scope && $0.hostAddress == port.hostAddress
                    }) else { return port }
                    return VMPublishedPort(protocol: port.protocol, hostAddress: port.hostAddress, scope: port.scope,
                                           hostPort: Int(match.hostPort), guestPort: port.guestPort)
                })
            }
        } catch RunNetworkError.unavailable {
            return try await openSession(vm: vm, run: run, spec: spec) { $0 }
        }
    }

    private func openSession(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
                             adjust: (VMNetwork) -> VMNetwork) async throws -> RunNetworkAttachment? {
        let network: VMNetwork
        do {
            network = adjust(try ConfigurationParser.validateVMSpec(Data(spec.normalizedJSON.utf8)).spec.network)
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
        defer { if let brokerChannel { LibC.close(brokerChannel) } }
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
        // W08D3: the closed session's last denials, read during its close.
        denials.close(runID: runID)
        await writeDenials()
    }

    /// Also supervises koala-broker: a dead broker is restarted (with
    /// backoff) and every live run re-attached with its existing channel.
    func failedRuns() async -> [String] {
        if let broker {
            for runID in await broker.check() {
                // The broker refused a run it served before (its policy was
                // removed or disabled meanwhile): that run's grants stay
                // unavailable until it restarts.
                ManagerLog.write("broker grants unavailable for run \(runID) after a broker restart")
            }
        }
        return await table?.failedRuns() ?? []
    }

    func brokerEnvironment(runID: String) async -> [String: String] {
        await broker?.environment(runID: runID) ?? [:]
    }

    func hasSession(runID: String) async -> Bool { await table?.hasSession(runID: runID) ?? false }

    func observation(runID: String) async -> NetworkSessionObservation? {
        await table?.observation(runID: runID)
    }
}
