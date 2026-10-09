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

    init(helper: URL?, diagnosticsRoot: URL, routes: NetworkRouteSnapshot) throws {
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
        // B01A2a: broker grants compile and show in inspect; the manager runs
        // koala-broker only from B01A2b. Until then the start fails, plainly.
        if network.allow.contains(where: { if case .broker = $0 { return true } else { return false } }) {
            throw RunNetworkError.unavailable("broker grants need koala-broker, which this manager does not run yet")
        }
        let attachment: NetworkSessionAttachment
        do {
            attachment = try await table.open(
                vmID: vm.id, runID: run.id, specGeneration: UInt64(spec.generation), network: network)
        } catch NetworkSessionTableError.policyInvalid(let pointer, let reason) {
            throw RunNetworkError.policyInvalid(pointer: pointer, reason: reason)
        } catch NetworkSessionTableError.unavailable(let reason) {
            throw RunNetworkError.unavailable(reason)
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

    func close(runID: String) async { await table?.close(runID: runID) }

    func failedRuns() async -> [String] { await table?.failedRuns() ?? [] }

    func hasSession(runID: String) async -> Bool { await table?.hasSession(runID: runID) ?? false }
}
