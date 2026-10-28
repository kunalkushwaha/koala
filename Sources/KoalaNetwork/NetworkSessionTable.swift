import Foundation
import KoalaConfiguration

/// S01B2A/S01C1: the manager's per-run network sessions and their route
/// transitions. A session activates against the current route snapshot; a
/// route event moves every session fail-closed: suspend (the helper closes
/// every flow and blocks dials), recompile the unchanged user policy against
/// the new snapshot, then resume at the newer revision once acknowledged.
/// Any failure fails that session alone. Nothing ever falls back to an older
/// snapshot or to unrestricted networking.
public enum NetworkSessionTableError: Error, Equatable, Sendable {
    case unavailable(String)
    case policyInvalid(pointer: String, reason: String)
}

public struct NetworkSessionAttachment: Sendable {
    public let packet: FileHandle
    public let policyDigest: String
    public let published: [NetworkPublishedPort]
}

public actor NetworkSessionTable {
    public static let guest = NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee")
    public static let gateway = NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd")
    public static let quotas = NetworkQuotas(maxFlows: 256, maxPendingDials: 32)

    public enum Phase: String, Sendable { case activating, active, suspended }

    struct Entry {
        let handle: NetworkSessionHandle
        let network: VMNetwork
        let digest: String
        var revision: UInt64
        var phase: Phase
        /// An exchange with the helper (activation, suspend, resume) is in
        /// flight; nothing else may read its lifecycle channel meanwhile.
        var busy: Bool
    }

    private let provider: any NetworkSessionProvider
    private var entries: [String: Entry] = [:]
    private var failed: Set<String> = []
    public private(set) var routes: NetworkRouteSnapshot
    public private(set) var uncertain = false
    private var pending: HostRouteEvent?
    private var draining = false
    private var idle: [CheckedContinuation<Void, Never>] = []

    public init(provider: any NetworkSessionProvider, routes: NetworkRouteSnapshot) {
        self.provider = provider; self.routes = routes
    }

    // MARK: Sessions

    public func open(
        vmID: String, runID: String, specGeneration: UInt64, network: VMNetwork, brokerChannel: Int32? = nil
    ) async throws -> NetworkSessionAttachment {
        let snapshot = routes
        let policy: CompiledNetworkPolicy
        do {
            policy = try NetworkPolicyCompiler.compile(network, routes: snapshot)
        } catch let error as NetworkPolicyError {
            throw NetworkSessionTableError.policyInvalid(pointer: error.pointer, reason: error.reason)
        }
        let activation = policy.activation(
            vmId: vmID, runId: runID, specGeneration: specGeneration, routes: snapshot,
            guest: Self.guest, gateway: Self.gateway, quotas: Self.quotas)
        let opened: NetworkSessionOpenResult
        do { opened = try await provider.openSession(activation, brokerChannel: brokerChannel) } catch {
            if error is CancellationError { throw error }
            throw NetworkSessionTableError.unavailable(String(describing: error))
        }
        entries[runID] = Entry(handle: opened.handle, network: network, digest: policy.digest,
                               revision: snapshot.routeRevision, phase: .activating, busy: true)
        do {
            let active = try await provider.activate(opened.handle)
            guard entries[runID] != nil else { throw CancellationError() }
            entries[runID]?.phase = .active
            entries[runID]?.busy = false
            // Catch up with any route event that arrived during activation.
            try await catchUp(runID)
            return NetworkSessionAttachment(packet: opened.packetEndpoint.fileHandle,
                                            policyDigest: policy.digest, published: active.published)
        } catch {
            await close(runID: runID)
            if error is CancellationError { throw error }
            throw NetworkSessionTableError.unavailable(String(describing: error))
        }
    }

    public func close(runID: String) async {
        failed.remove(runID)
        guard let entry = entries.removeValue(forKey: runID) else { return }
        try? await provider.closeSession(entry.handle)
    }

    /// Observes every idle session (draining helper events, so the helper's
    /// writer never stalls) and returns the runs whose session has failed.
    public func failedRuns() async -> [String] {
        for (runID, entry) in entries where !failed.contains(runID) && !entry.busy {
            let observation = try? await provider.observe(entry.handle)
            // The session may have been closed or become busy meanwhile.
            guard let current = entries[runID], current.handle == entry.handle else { continue }
            if observation == nil || observation?.phase == .failed || observation?.helperAlive == false {
                failed.insert(runID)
            }
        }
        return Array(failed)
    }

    public func hasSession(runID: String) -> Bool {
        entries[runID] != nil && !failed.contains(runID)
    }

    /// W17A: a run's session counters for `koala stats`. Nil when the run
    /// has no session, it failed, or an exchange owns its lifecycle channel.
    public func observation(runID: String) async -> NetworkSessionObservation? {
        guard let entry = entries[runID], !entry.busy, !failed.contains(runID) else { return nil }
        return try? await provider.observe(entry.handle)
    }

    /// For evidence and tests: a session's phase and route revision.
    public func state(runID: String) -> (phase: Phase, revision: UInt64)? {
        entries[runID].map { ($0.phase, $0.revision) }
    }

    @_spi(Testing) public func handle(runID: String) -> NetworkSessionHandle? { entries[runID]?.handle }

    // MARK: Route transitions

    /// Queues a route event. Only the newest event is kept: a snapshot
    /// supersedes older ones, and uncertainty suspends before any rescan.
    public func routeEvent(_ event: HostRouteEvent) {
        pending = event
        guard !draining else { return }
        draining = true
        Task { await self.drain() }
    }

    /// Returns once every queued route event has been applied.
    public func settle() async {
        guard draining else { return }
        await withCheckedContinuation { idle.append($0) }
    }

    private func drain() async {
        while let event = pending {
            pending = nil
            switch event {
            case .uncertain:
                uncertain = true
                for runID in entries.keys.sorted() { await guarded(runID) { try await self.suspend(runID) } }
            case .snapshot(let snapshot):
                guard snapshot.routeRevision > routes.routeRevision else { continue }
                routes = snapshot
                uncertain = false
                for runID in entries.keys.sorted() {
                    if case .uncertain = pending { break }  // suspend first
                    await guarded(runID) { try await self.transition(runID, to: snapshot) }
                }
            }
        }
        draining = false
        let waiting = idle; idle = []
        for continuation in waiting { continuation.resume() }
    }

    /// Brings one session to the current route state.
    private func catchUp(_ runID: String) async throws {
        if uncertain { try await suspend(runID) }
        else if let entry = entries[runID], entry.revision < routes.routeRevision {
            try await transition(runID, to: routes)
        }
    }

    private func guarded(_ runID: String, _ body: () async throws -> Void) async {
        guard let entry = entries[runID], !failed.contains(runID), entry.phase != .activating else { return }
        do { try await body() } catch {
            // Closed meanwhile: nothing to fail.
            if entries[runID] != nil { failed.insert(runID) }
        }
    }

    private func suspend(_ runID: String) async throws {
        guard let entry = entries[runID], entry.phase == .active else { return }
        entries[runID]?.busy = true
        defer { entries[runID]?.busy = false }
        _ = try await provider.suspendEgress(entry.handle, reason: "route-change")
        entries[runID]?.phase = .suspended
    }

    private func transition(_ runID: String, to snapshot: NetworkRouteSnapshot) async throws {
        guard let entry = entries[runID], entry.revision < snapshot.routeRevision else { return }
        try await suspend(runID)
        // The user policy is unchanged; only its environment is.
        let policy = try NetworkPolicyCompiler.compile(entry.network, routes: snapshot)
        guard policy.digest == entry.digest else {
            throw NetworkSessionTableError.unavailable("policy digest changed across routes")
        }
        guard let current = entries[runID] else { return }
        entries[runID]?.busy = true
        defer { entries[runID]?.busy = false }
        _ = try await provider.resumeEgress(
            current.handle, routeRevision: snapshot.routeRevision,
            prohibitedPrefixes: snapshot.prohibitedPrefixes, protectedPrefixes: snapshot.protectedPrefixes,
            hostPrefixes: snapshot.hostPrefixes, policyDigest: entry.digest)
        entries[runID]?.revision = snapshot.routeRevision
        entries[runID]?.phase = .active
    }
}
