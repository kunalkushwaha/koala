import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaSystem

private final class LiveNetworkSession: @unchecked Sendable {
    let handle: NetworkSessionHandle
    let activation: NetworkActivation
    let pid: pid_t
    let packetEndpoint: NetworkPacketEndpoint
    var lifecycleFD: Int32
    var phase: NetworkSessionPhase = .opened
    var lastSequence: UInt64 = 0
    var routeRevision: UInt64
    var activeFlows = 0
    var openedFlows: UInt64 = 0
    var closedFlows: UInt64 = 0
    var denialEvents: UInt64 = 0
    var counters = NetworkCounters.zero
    var failure: String?
    var published: [NetworkPublishedPort] = []
    /// S01B2B: the helper's stated reason when it closes (`reason: error`).
    var closeReason: String?
    var reserved = true
    var reaped = false
    /// C63: one reader of `lifecycleFD` at a time. The provider is an actor,
    /// and it awaits each read: without this, an `observe` could read the
    /// same descriptor while `suspendEgress` waits for its acknowledgement,
    /// and each would get part of a line. Actor-isolated.
    var reading = false
    var readWaiters: [CheckedContinuation<Void, Never>] = []
    /// C63: the bytes of a line not yet complete when a read timed out; the
    /// next read continues it.
    var carry = Data()

    init(
        handle: NetworkSessionHandle, activation: NetworkActivation,
        pid: pid_t, packetEndpoint: NetworkPacketEndpoint, lifecycleFD: Int32
    ) {
        self.handle = handle; self.activation = activation
        self.pid = pid; self.packetEndpoint = packetEndpoint; self.lifecycleFD = lifecycleFD
        self.routeRevision = activation.routeRevision
    }
}

private struct LifecycleControl: Encodable {
    let type: String
    let routeRevision: UInt64?
    let policyDigest: String?
    let prohibitedPrefixes: [String]?
    var protectedPrefixes: [String]? = nil
    var hostPrefixes: [String]? = nil
}

private enum ReadResult { case line(Data), timeout, eof }

public actor DedicatedNetworkSessionProvider: NetworkSessionProvider {
    private let helper: URL
    private let diagnosticsRoot: URL
    private let limits: NetworkProviderLimits
    private let confinement: @Sendable (pid_t) throws -> Void
    /// L04B3: on Linux the helper starts confined; script stand-ins in tests
    /// start without it.
    private let confineSpawn: Bool
    /// L04B3: a syscall list replacing the learned one (learning only).
    private let spawnSyscalls: [String]?
    private var sessions: [NetworkSessionHandle: LiveNetworkSession] = [:]
    private var retiredRunIDs: Set<String> = []
    private var reservedFlows = 0
    private var reservedPendingDials = 0
    private var reservedSocketBytes = 0
    private var reservedDescriptors = 0
    /// L08F3: koala-net's `sha256:` identity; when set, the file is checked
    /// against it before each start (ExecutableIdentity).
    private let helperIdentifier: String?
    /// W08D3: receives every denial the helper reports, synchronously.
    private let denials: FlowDenialLedger?
    /// C47 (#454 review, N1): kept stderr files expire after this long,
    /// swept at most hourly as sessions open; nil keeps them.
    private var diagnosticsRetention: TimeInterval?
    private var lastDiagnosticsSweep = Date.distantPast
    /// C57 (#472): where the line saying why a stderr file was kept goes.
    private let log: @Sendable (String) -> Void

    /// C06A: every helper must be App Sandboxed (`NetworkHelperConfinement`).
    public init(
        helper: URL, diagnosticsRoot: URL, limits: NetworkProviderLimits = .init(),
        helperIdentifier: String? = nil, denials: FlowDenialLedger? = nil
    ) throws {
        try self.init(helper: helper, diagnosticsRoot: diagnosticsRoot, limits: limits,
                      confinement: NetworkHelperConfinement.verify, helperIdentifier: helperIdentifier,
                      denials: denials)
    }

    /// Tests only: another confinement check, so protocol tests can use
    /// script helpers.
    @_spi(Testing) public init(
        helper: URL, diagnosticsRoot: URL, limits: NetworkProviderLimits = .init(),
        confinement: @escaping @Sendable (pid_t) throws -> Void,
        confineSpawn: Bool = true, spawnSyscalls: [String]? = nil, helperIdentifier: String? = nil,
        denials: FlowDenialLedger? = nil, log: @escaping @Sendable (String) -> Void = ManagerLog.write
    ) throws {
        self.log = log
        self.helperIdentifier = helperIdentifier
        self.denials = denials
        self.confineSpawn = confineSpawn
        self.spawnSyscalls = spawnSyscalls
        self.helper = helper.standardizedFileURL
        self.diagnosticsRoot = diagnosticsRoot.standardizedFileURL
        self.limits = limits
        self.confinement = confinement
        try Self.validateHelper(self.helper)
        try Self.secureDirectory(self.diagnosticsRoot)
        guard limits.maxSessions > 0, limits.maxAggregateFlows > 0,
              limits.maxAggregatePendingDials > 0,
              limits.maxAggregateSocketBytes > 0,
              limits.maxAggregateDescriptors > 0,
              limits.packetSendBytes > 0, limits.packetReceiveBytes > 0 else {
            throw NetworkProviderError.invalidActivation("provider limits must be positive")
        }
    }

    deinit {
        for record in sessions.values {
            try? record.packetEndpoint.fileHandle.close()
            if record.lifecycleFD >= 0 { close(record.lifecycleFD) }
            _ = kill(record.pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(record.pid, &status, WNOHANG)
        }
    }

    public func openSession(
        _ activation: NetworkActivation
    ) async throws -> NetworkSessionOpenResult {
        try await openSession(activation, brokerChannel: nil)
    }

    public func openSession(
        _ activation: NetworkActivation, brokerChannel: Int32?
    ) async throws -> NetworkSessionOpenResult {
        try Self.validate(activation)
        // B01A2b: a broker channel exactly when the activation has brokers.
        guard (brokerChannel != nil) == !(activation.brokers ?? []).isEmpty else {
            throw NetworkProviderError.invalidActivation("broker channel and broker grants disagree")
        }
        guard !retiredRunIDs.contains(activation.runId),
              !sessions.values.contains(where: { $0.activation.runId == activation.runId }) else {
            throw NetworkProviderError.invalidActivation("run ID was already used")
        }
        let socketBytes = 2 * (Int(limits.packetSendBytes) + Int(limits.packetReceiveBytes))
        let descriptors = brokerChannel == nil ? 5 : 6
        guard sessions.values.lazy.filter(\.reserved).count < limits.maxSessions else {
            throw NetworkProviderError.resourceExhausted("session limit")
        }
        guard reservedFlows + activation.quotas.maxFlows <= limits.maxAggregateFlows else {
            throw NetworkProviderError.resourceExhausted("aggregate flow limit")
        }
        guard reservedPendingDials + activation.quotas.maxPendingDials
                <= limits.maxAggregatePendingDials else {
            throw NetworkProviderError.resourceExhausted("aggregate pending-dial limit")
        }
        guard reservedSocketBytes + socketBytes <= limits.maxAggregateSocketBytes else {
            throw NetworkProviderError.resourceExhausted("aggregate socket-buffer limit")
        }
        guard reservedDescriptors + descriptors <= limits.maxAggregateDescriptors else {
            throw NetworkProviderError.resourceExhausted("aggregate descriptor limit")
        }

        sweepDiagnosticsIfDue()
        let handle = NetworkSessionHandle(rawValue: UUID().uuidString.lowercased())
        let spawned = try spawn(handle: handle, brokerChannel: brokerChannel)
        let packetEndpoint = NetworkPacketEndpoint(descriptor: spawned.packetFD)
        let record = LiveNetworkSession(
            handle: handle, activation: activation, pid: spawned.pid,
            packetEndpoint: packetEndpoint, lifecycleFD: spawned.lifecycleFD)
        sessions[handle] = record
        retiredRunIDs.insert(activation.runId)
        reservedFlows += activation.quotas.maxFlows
        reservedPendingDials += activation.quotas.maxPendingDials
        reservedSocketBytes += socketBytes
        reservedDescriptors += descriptors
        return NetworkSessionOpenResult(
            handle: handle, packetEndpoint: packetEndpoint,
            helperPID: spawned.pid)
    }

    public func activate(
        _ handle: NetworkSessionHandle
    ) async throws -> NetworkSessionObservation {
        let record = try live(handle)
        guard record.phase == .opened else {
            throw NetworkProviderError.invalidPhase(record.phase.rawValue)
        }
        do {
            var data = try Self.encoder.encode(record.activation); data.append(0x0a)
            try Self.writeAll(record.lifecycleFD, data)
            let event = try await readEvent(record, timeoutMilliseconds: 10_000)
            guard event == "ready" else {
                // A helper that cannot start (a publish bind collision) says why.
                if event == "closed", let reason = record.closeReason {
                    throw NetworkProviderError.helperFailed("closed before ready: \(reason)")
                }
                throw NetworkProviderError.protocolViolation("first event was \(event)")
            }
            guard sessions[handle] === record else { throw NetworkProviderError.staleHandle }
            // C06A: after `ready`, so the helper's sandbox is in place; before
            // `active`, so the worker never gets the packet path of an
            // unconfined helper.
            try confinement(record.pid)
            record.phase = .active
            return observation(record)
        } catch NetworkProviderError.helperFailed("lifecycle EOF") {
            // W19B F1: a helper that refuses its activation (a public-suffix
            // grant in a spec made before the CLI refused it, say) says why on
            // stderr and exits; pass that on, not "lifecycle EOF".
            let error = Self.refusal(diagnosticsURL(handle)).map {
                NetworkProviderError.helperFailed("refused the activation: \($0)")
            } ?? NetworkProviderError.helperFailed("lifecycle EOF")
            fail(record, error: error); throw error
        } catch {
            fail(record, error: error); throw error
        }
    }

    /// W19B F1: the first `koala-net: ` line of a helper's stderr file, with
    /// the prefix dropped: at most 4 KiB is read, the line is cut to 300
    /// characters, and controls are replaced with `?`. Nil when there's none.
    static func refusal(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096), !data.isEmpty else { return nil }
        let prefix = "koala-net: "
        guard let line = String(decoding: data, as: UTF8.self).split(separator: "\n")
            .first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let text = String(line.dropFirst(prefix.count).prefix(300)).unicodeScalars.map { scalar -> Character in
            scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format
                || scalar.value == 0x2028 || scalar.value == 0x2029 ? "?" : Character(scalar)
        }
        let result = String(text).trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    public func observe(
        _ handle: NetworkSessionHandle
    ) async throws -> NetworkSessionObservation {
        let record = try live(handle)
        do {
            while true {
                // C63: if another call is reading, it ingests the events.
                guard let result = await nextLine(record, timeoutMilliseconds: 0, unlessBusy: true) else {
                    return checkProcess(record)
                }
                switch result {
                case .line(let data): _ = try ingest(data, record: record)
                case .timeout: return checkProcess(record)
                case .eof:
                    fail(record, error: NetworkProviderError.helperFailed("lifecycle EOF"))
                    return observation(record)
                }
            }
        } catch {
            fail(record, error: error); throw error
        }
    }

    public func suspendEgress(
        _ handle: NetworkSessionHandle, reason: String
    ) async throws -> NetworkSessionObservation {
        let record = try live(handle)
        guard record.phase == .active else {
            throw NetworkProviderError.invalidPhase(record.phase.rawValue)
        }
        guard !reason.isEmpty && reason.utf8.count <= 256 else {
            throw NetworkProviderError.invalidActivation("suspension reason")
        }
        do {
            try send(LifecycleControl(
                type: "suspend", routeRevision: nil, policyDigest: nil,
                prohibitedPrefixes: nil), to: record)
            let event = try await acknowledgement(record, expected: "suspended", withinMilliseconds: 5_000)
            guard event == "suspended" else {
                throw NetworkProviderError.protocolViolation("expected suspended, got \(event)")
            }
            record.phase = .suspended
            return observation(record)
        } catch { fail(record, error: error); throw error }
    }

    public func resumeEgress(
        _ handle: NetworkSessionHandle, routeRevision: UInt64,
        prohibitedPrefixes: [String], protectedPrefixes: [String], hostPrefixes: [String],
        policyDigest: String
    ) async throws -> NetworkSessionObservation {
        let record = try live(handle)
        guard record.phase == .suspended else {
            throw NetworkProviderError.invalidPhase(record.phase.rawValue)
        }
        guard routeRevision > record.routeRevision,
              policyDigest == record.activation.policyDigest else {
            throw NetworkProviderError.invalidActivation("resume revision or policy digest")
        }
        try Self.validatePrefixes(prohibitedPrefixes)
        try Self.validatePrefixes(protectedPrefixes)
        try Self.validatePrefixes(hostPrefixes)
        do {
            try send(LifecycleControl(
                type: "resume", routeRevision: routeRevision, policyDigest: policyDigest,
                prohibitedPrefixes: prohibitedPrefixes, protectedPrefixes: protectedPrefixes,
                hostPrefixes: hostPrefixes), to: record)
            let event = try await acknowledgement(record, expected: "resumed", withinMilliseconds: 5_000)
            guard event == "resumed", record.routeRevision == routeRevision else {
                throw NetworkProviderError.protocolViolation("resume acknowledgement mismatch")
            }
            record.phase = .active
            return observation(record)
        } catch { fail(record, error: error); throw error }
    }

    public func closeSession(_ handle: NetworkSessionHandle) async throws {
        let record = try live(handle)
        // W08D3: events written since the last observation (denials among
        // them) are read before the channel closes.
        await drainPending(record)
        if record.lifecycleFD >= 0 {
            try? send(LifecycleControl(
                type: "close", routeRevision: nil, policyDigest: nil,
                prohibitedPrefixes: nil), to: record)
            shutdown(record.lifecycleFD, Int32(SHUT_WR))
        }
        let pid = record.pid
        let ending = await Task.detached { Self.reap(pid, milliseconds: 2_000) }.value
        var stoppedWith: String?
        var exited = ending != .running
        if !exited {
            _ = kill(pid, SIGTERM); stoppedWith = "SIGTERM"
            exited = await Task.detached { Self.wait(pid, milliseconds: 1_000) }.value
        }
        if !exited {
            _ = kill(pid, SIGKILL)
            let killed = await Task.detached { Self.wait(pid, milliseconds: 1_000) }.value
            stoppedWith = killed ? "SIGKILL" : "SIGKILL, and it had not ended 1 s later"
        }
        record.reaped = true
        await drainPending(record)
        // C47 (#421, #454 review B1): clean only when the helper ended on its
        // own after the close request, with exit status 0, saying it closed
        // normally (its control channel or its packet path closed). A crash,
        // a nonzero exit, a kill, a status reaped elsewhere (ECHILD) or any
        // other close reason keeps the stderr file.
        let closedCleanly = ending == .exited(0)
            && [nil, "control-closed", "packet-closed"].contains(record.closeReason)
        try? record.packetEndpoint.fileHandle.close()
        if record.lifecycleFD >= 0 { close(record.lifecycleFD); record.lifecycleFD = -1 }
        release(record)
        sessions.removeValue(forKey: handle)
        // C47 (#421): a clean close's stderr only says the session ended; a
        // failed or killed helper's is kept for diagnosis, and expires with
        // the logs (`removeExpiredDiagnostics`).
        if closedCleanly && record.phase != .failed {
            _ = unlink(diagnosticsURL(handle).path)
        } else if FileManager.default.fileExists(atPath: diagnosticsURL(handle).path) {
            // C57 (#472): a killed or frozen helper often writes nothing, so
            // the log says why its file was kept.
            log("network helper for run \(record.activation.runId) " +
                Self.howItEnded(ending, stoppedWith: stoppedWith, closeReason: record.closeReason,
                                failure: record.phase == .failed ? record.failure ?? "unknown" : nil) +
                "; kept its diagnostics file \(diagnosticsURL(handle).path)")
        }
    }

    /// C57 (#472): how a helper ended, for the line that says why its stderr
    /// file was kept.
    static func howItEnded(_ ending: Ending, stoppedWith: String?, closeReason: String?,
                           failure: String?) -> String {
        var text: String
        switch ending {
        case .running: text = "did not end within 2 s of the close; stopped with \(stoppedWith ?? "SIGKILL")"
        case .exited(let status): text = "exited \(status)"
        case .signaled(let signal): text = "ended by signal \(signal)"
        case .reapedElsewhere: text = "ended, its status collected elsewhere"
        }
        if let closeReason, !["control-closed", "packet-closed"].contains(closeReason) {
            text += ", saying \(logSafe(closeReason))"
        }
        if let failure { text += ", after the session failed (\(logSafe(failure)))" }
        return text
    }

    /// The helper's own words, on one line of `manager.log`: C0 and C1
    /// controls, Unicode line and paragraph separators and bidi controls are
    /// written as `\u{…}` (the CLI's `TerminalText.escape` set, and U+2028 and
    /// U+2029), so they can't forge a line, drive a terminal reading the log,
    /// or reorder one.
    static func logSafe(_ value: String) -> String {
        let bidi: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D,
                                 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        return String(value.prefix(200).unicodeScalars.flatMap { scalar -> [Character] in
            let v = scalar.value
            return v < 0x20 || v == 0x7f || (0x80...0x9f).contains(v) || v == 0x2028 || v == 0x2029
                || bidi.contains(v) || v == 0xfffd
                ? Array("\\u{\(String(v, radix: 16))}") : [Character(scalar)]
        })
    }

    private func diagnosticsURL(_ handle: NetworkSessionHandle) -> URL {
        diagnosticsRoot.appendingPathComponent("\(handle.rawValue).stderr.log")
    }

    /// C47 (#454 review, N1): from now on, kept stderr files older than
    /// RETENTION are removed as sessions open, at most once an hour, never a
    /// live session's.
    public func expireDiagnostics(after retention: TimeInterval) {
        diagnosticsRetention = retention
    }

    private func sweepDiagnosticsIfDue(now: Date = Date()) {
        guard let diagnosticsRetention, now.timeIntervalSince(lastDiagnosticsSweep) >= 3_600 else { return }
        lastDiagnosticsSweep = now
        _ = Self.removeExpiredDiagnostics(
            in: diagnosticsRoot, olderThan: now.addingTimeInterval(-diagnosticsRetention),
            keeping: Set(sessions.keys.map { "\($0.rawValue).stderr.log" }))
    }

    /// C47 (#421): removes the helper stderr files in ROOT last modified
    /// before CUTOFF: regular files named `*.stderr.log` only, never a link
    /// or a directory, and none named in KEEPING. ROOT itself must be a
    /// directory of this user, not a link (#454 review, N2). Returns how
    /// many were removed.
    public static func removeExpiredDiagnostics(
        in root: URL, olderThan cutoff: Date, keeping: Set<String> = []
    ) -> Int {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              rootInfo.st_uid == geteuid(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return 0
        }
        var removed = 0
        for name in names where name.hasSuffix(".stderr.log") && !keeping.contains(name) {
            let path = root.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            #if canImport(Darwin)
            let modified = TimeInterval(info.st_mtimespec.tv_sec)
            #else
            let modified = TimeInterval(info.st_mtim.tv_sec)
            #endif
            guard modified < cutoff.timeIntervalSince1970 else { continue }
            if unlink(path) == 0 { removed += 1 }
        }
        return removed
    }

    @_spi(Testing) public func killHelper(_ handle: NetworkSessionHandle) throws {
        let record = try live(handle)
        guard kill(record.pid, SIGKILL) == 0 else {
            throw NetworkProviderError.system("kill helper", errno)
        }
    }

    @_spi(Testing) public func dropWorkerAuthority(_ handle: NetworkSessionHandle) throws {
        let record = try live(handle)
        guard record.lifecycleFD >= 0 else { throw NetworkProviderError.staleHandle }
        close(record.lifecycleFD); record.lifecycleFD = -1
    }

    @_spi(Testing) public func aggregateReservation() -> (Int, Int, Int, Int) {
        (reservedFlows, reservedPendingDials, reservedSocketBytes, reservedDescriptors)
    }

    private func live(_ handle: NetworkSessionHandle) throws -> LiveNetworkSession {
        guard let value = sessions[handle] else { throw NetworkProviderError.staleHandle }
        return value
    }

    /// Events a helper sends on its own while the provider waits for an
    /// acknowledgement: they are applied as usual and skipped. C63 (#522):
    /// `counters` (W17C, every 5 s) was missing, so a report that crossed a
    /// `suspend` failed the session and killed its helper.
    static let routineEvents: Set<String> = ["flow-open", "flow-close", "frame-denied", "counters"]

    /// Reads events until EXPECTED, within one deadline. Flow events queued
    /// before the control, and the flow closes a suspension itself causes,
    /// arrive first on the same channel; they are ingested (counters, sequence)
    /// rather than mistaken for the acknowledgement (S01C3). Any other event
    /// is returned for the caller to reject.
    private func acknowledgement(
        _ record: LiveNetworkSession, expected: String, withinMilliseconds limit: Int32
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(Double(limit) / 1_000)
        while true {
            let remaining = Int32(max(1, deadline.timeIntervalSinceNow * 1_000))
            let event = try await readEvent(record, timeoutMilliseconds: remaining)
            guard Self.routineEvents.contains(event) else { return event }
            guard Date() < deadline else { throw NetworkProviderError.helperFailed("event timeout") }
        }
    }

    private func readEvent(
        _ record: LiveNetworkSession, timeoutMilliseconds: Int32
    ) async throws -> String {
        let result = await nextLine(record, timeoutMilliseconds: timeoutMilliseconds) ?? .timeout
        guard sessions[record.handle] === record else { throw NetworkProviderError.staleHandle }
        switch result {
        case .line(let data): return try ingest(data, record: record)
        case .timeout: throw NetworkProviderError.helperFailed("event timeout")
        case .eof: throw NetworkProviderError.helperFailed("lifecycle EOF")
        }
    }

    private func ingest(_ data: Data, record: LiveNetworkSession) throws -> String {
        // S02A2B2: the transition is a pure function, so it can be fuzzed;
        // the record changes only when the event is accepted.
        var state = NetworkEventState(
            runId: record.activation.runId, maxFlows: record.activation.quotas.maxFlows,
            requested: record.activation.publish, phase: record.phase, lastSequence: record.lastSequence,
            routeRevision: record.routeRevision, activeFlows: record.activeFlows,
            openedFlows: record.openedFlows, closedFlows: record.closedFlows,
            denialEvents: record.denialEvents, published: record.published, closeReason: record.closeReason,
            counters: record.counters)
        let kind = try state.apply(data)
        record.counters = state.counters
        record.lastSequence = state.lastSequence; record.routeRevision = state.routeRevision
        record.activeFlows = state.activeFlows; record.openedFlows = state.openedFlows
        record.closedFlows = state.closedFlows; record.denialEvents = state.denialEvents
        record.published = state.published; record.closeReason = state.closeReason
        if let denial = state.denial {
            denials?.record(vmID: record.activation.vmId, runID: record.activation.runId, denial)
        }
        return kind
    }

    /// W08D3: ingests every line already waiting, best effort: a closing
    /// session's last events still count, and nothing here can fail it.
    private func drainPending(_ record: LiveNetworkSession) async {
        guard record.lifecycleFD >= 0 else { return }
        for _ in 0..<4_096 {
            let result = await nextLine(record, timeoutMilliseconds: 0)
            guard case .line(let data) = result, (try? ingest(data, record: record)) != nil else { return }
        }
    }

    /// S01B1: the ready report must name exactly the requested listeners,
    /// in order, each with an actual port (the requested one, if fixed).
    static func boundListeners(
        _ value: Any?, requested: [NetworkPublishedPort]
    ) throws -> [NetworkPublishedPort] {
        let reports = value as? [Any] ?? (value == nil && requested.isEmpty ? [] : nil)
        guard let reports, reports.count == requested.count else {
            throw NetworkProviderError.protocolViolation("ready does not report the requested listeners")
        }
        return try zip(reports, requested).map { report, request in
            guard let object = report as? [String: Any],
                  Set(object.keys) == ["protocol", "scope", "hostAddress", "hostPort", "guestPort"],
                  object["protocol"] as? String == request.protocolName.rawValue,
                  object["scope"] as? String == request.scope.rawValue,
                  object["hostAddress"] as? String == request.hostAddress,
                  positiveInteger(object["guestPort"]) == UInt64(request.guestPort),
                  let port = positiveInteger(object["hostPort"]), port <= 65_535,
                  request.hostPort == 0 || port == UInt64(request.hostPort) else {
                throw NetworkProviderError.protocolViolation("ready reports a listener that was not requested")
            }
            return NetworkPublishedPort(protocolName: request.protocolName, scope: request.scope,
                                        hostAddress: request.hostAddress, hostPort: UInt16(port),
                                        guestPort: request.guestPort)
        }
    }

    private func checkProcess(_ record: LiveNetworkSession) -> NetworkSessionObservation {
        if !record.reaped {
            var status: Int32 = 0
            let result = waitpid(record.pid, &status, WNOHANG)
            if result == record.pid {
                record.reaped = true
                fail(record, error: NetworkProviderError.helperFailed("helper exited status \(status)"))
            }
        }
        return observation(record)
    }

    private func fail(_ record: LiveNetworkSession, error: Error) {
        record.phase = .failed; record.failure = String(describing: error)
        record.activeFlows = 0
        try? record.packetEndpoint.fileHandle.close()
        if record.lifecycleFD >= 0 {
            close(record.lifecycleFD); record.lifecycleFD = -1
        }
        if !record.reaped { _ = kill(record.pid, SIGTERM) }
        release(record)
    }

    private func release(_ record: LiveNetworkSession) {
        guard record.reserved else { return }
        record.reserved = false
        reservedFlows -= record.activation.quotas.maxFlows
        reservedPendingDials -= record.activation.quotas.maxPendingDials
        reservedSocketBytes -= 2 * (Int(limits.packetSendBytes) + Int(limits.packetReceiveBytes))
        reservedDescriptors -= (record.activation.brokers ?? []).isEmpty ? 5 : 6
    }

    private func observation(_ record: LiveNetworkSession) -> NetworkSessionObservation {
        NetworkSessionObservation(
            handle: record.handle, runId: record.activation.runId,
            helperPID: record.pid, phase: record.phase,
            helperAlive: !record.reaped && record.phase != .failed,
            lastSequence: record.lastSequence, routeRevision: record.routeRevision,
            activeFlows: record.activeFlows, openedFlows: record.openedFlows,
            closedFlows: record.closedFlows, denialEvents: record.denialEvents,
            failure: record.failure, published: record.phase == .failed ? [] : record.published,
            counters: record.counters)
    }

    private func send(_ control: LifecycleControl, to record: LiveNetworkSession) throws {
        var data = try Self.encoder.encode(control); data.append(0x0a)
        try Self.writeAll(record.lifecycleFD, data)
    }

    private struct Spawned { let pid: pid_t; let packetFD: Int32; let lifecycleFD: Int32 }

    private func spawn(handle: NetworkSessionHandle, brokerChannel: Int32? = nil) throws -> Spawned {
        if let helperIdentifier {
            do { try ExecutableIdentity.verify(path: helper.path, identifier: helperIdentifier) } catch {
                let reason = "koala-net does not match its installed identity (\(error))"
                ManagerLog.write("refused to start: \(reason)")
                throw NetworkProviderError.helperFailed(reason)
            }
        }
        var packet: [Int32] = [-1, -1], lifecycle: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, LibC.datagramSocket, 0, &packet) == 0 else {
            throw NetworkProviderError.system("packet socketpair", errno)
        }
        guard socketpair(AF_UNIX, LibC.streamSocket, 0, &lifecycle) == 0 else {
            packet.forEach { close($0) }; throw NetworkProviderError.system("lifecycle socketpair", errno)
        }
        do {
            for descriptor in packet + lifecycle {
                try Self.closeOnExec(descriptor)
                #if canImport(Darwin)
                var noPipe: Int32 = 1
                guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noPipe,
                                 socklen_t(MemoryLayout.size(ofValue: noPipe))) == 0 else {
                    throw NetworkProviderError.system("SO_NOSIGPIPE", errno)
                }
                #endif  // L01B4: Linux writes pass MSG_NOSIGNAL (writeNoSignal)
            }
            for descriptor in packet {
                var send = limits.packetSendBytes, receive = limits.packetReceiveBytes
                guard setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &send,
                                 socklen_t(MemoryLayout.size(ofValue: send))) == 0,
                      setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receive,
                                 socklen_t(MemoryLayout.size(ofValue: receive))) == 0 else {
                    throw NetworkProviderError.system("packet buffer", errno)
                }
            }
            let stderrURL = diagnosticsURL(handle)
            let stderr = open(stderrURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            let null = open("/dev/null", O_RDWR | O_CLOEXEC)
            guard stderr >= 0, null >= 0 else { throw NetworkProviderError.system("open helper IO", errno) }
            defer { close(stderr); close(null) }
            let packetChild = try Self.spawnDuplicate(packet[1])
            let lifecycleChild = try Self.spawnDuplicate(lifecycle[1])
            let brokerChild = try brokerChannel.map { try Self.spawnDuplicate($0) }
            defer { close(packetChild); close(lifecycleChild); if let brokerChild { close(brokerChild) } }
            var map: [(source: Int32, target: Int32)] = [
                (null, 0), (null, 1), (stderr, 2), (packetChild, 3), (lifecycleChild, 4)]
            if let brokerChild { map.append((brokerChild, 5)) }  // B01A2b: the koala-broker channel
            #if canImport(Darwin)
            var actions: posix_spawn_file_actions_t? = nil
            var attributes: posix_spawnattr_t? = nil
            guard posix_spawn_file_actions_init(&actions) == 0,
                  posix_spawnattr_init(&attributes) == 0 else {
                throw NetworkProviderError.system("spawn initialization", errno)
            }
            defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
            guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
                throw NetworkProviderError.system("spawn close-on-exec", errno)
            }
            for (source, target) in map {
                guard posix_spawn_file_actions_adddup2(&actions, source, target) == 0 else {
                    throw NetworkProviderError.system("spawn descriptor map", errno)
                }
            }
            #endif
            let arguments = [helper.path, "--production", "--packet-fd", "3", "--lifecycle-fd", "4"]
            var argv = arguments.map { strdup($0) as UnsafeMutablePointer<CChar>? }; argv.append(nil)
            defer { argv.compactMap { $0 }.forEach { free($0) } }
            var pid: pid_t = 0
#if KOALA_FAULT_POINTS
            // S04A2B3a: the sandboxed helper reads no file; it is handed its
            // point, and the marker is claimed now (the manager learns of
            // the loss from the lifecycle EOF, not the exit status).
            let armed = FaultPoints.armedForChild(prefix: "net.")
            var environment: [UnsafeMutablePointer<CChar>?] = []
            var entry = environ
            while let value = entry.pointee { environment.append(strdup(value)); entry += 1 }
            if let armed { environment.append(strdup("KOALA_FAULT_POINT=" + armed.point)) }
            environment.append(nil)
            defer { environment.compactMap { $0 }.forEach { free($0) } }
#if canImport(Darwin)
            let result = posix_spawn(&pid, helper.path, &actions, &attributes, &argv, &environment)
#else
            let result = Self.spawnHelper(helper.path, argv, environment, map: map, pid: &pid,
                                          confined: confineSpawn, syscalls: spawnSyscalls)
#endif
            if result == 0, let armed { _ = FaultPoints.claim(marker: armed.marker, point: armed.point, pid: pid) }
#else
#if canImport(Darwin)
            let result = posix_spawn(&pid, helper.path, &actions, &attributes, &argv, environ)
#else
            // L01B4: the same descriptor map, with every other descriptor
            // closed; the manager's environment, as posix_spawn passes it.
            var inherited: [UnsafeMutablePointer<CChar>?] = []
            var entry = environ
            while let value = entry.pointee { inherited.append(value); entry += 1 }
            inherited.append(nil)
            let result = Self.spawnHelper(helper.path, argv, inherited, map: map, pid: &pid,
                                          confined: confineSpawn, syscalls: spawnSyscalls)
#endif
#endif
            guard result == 0 else { throw NetworkProviderError.system("posix_spawn helper", result) }
            close(packet[1]); packet[1] = -1
            close(lifecycle[1]); lifecycle[1] = -1
            return Spawned(pid: pid, packetFD: packet[0], lifecycleFD: lifecycle[0])
        } catch {
            for descriptor in packet + lifecycle where descriptor >= 0 { close(descriptor) }
            throw error
        }
    }

    #if !canImport(Darwin)
    /// L04B3: the helper starts confined (NetworkHelperProfile), or not at all.
    private static func spawnHelper(
        _ path: String, _ argv: [UnsafeMutablePointer<CChar>?], _ envp: [UnsafeMutablePointer<CChar>?],
        map: [(source: Int32, target: Int32)], pid: inout pid_t, confined: Bool, syscalls: [String]?
    ) -> Int32 {
        guard confined else { return spawnMapped(path, argv, envp, map: map, pid: &pid) }
        var profile = syscalls.map { NetworkHelperProfile.profile(helper: path, syscalls: $0) }
            ?? NetworkHelperProfile.profile(helper: path)
        // L09F3: its own namespaces and a private /proc where the host allows
        // them; the session's network is the host's, which it serves.
        profile.namespaces = Namespaces.available ? .privateProc : .none
        return spawnConfined(path, argv, envp, map: map, confinement: profile, pid: &pid)
    }
    #endif

    private static var encoder: JSONEncoder {
        let value = JSONEncoder(); value.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return value
    }

    /// C63: reads the session's next line, one reader at a time: a caller
    /// waits its turn, in order, or with `unlessBusy` gets nil at once. A
    /// line cut by the timeout is kept in `carry` for the next read.
    private func nextLine(
        _ record: LiveNetworkSession, timeoutMilliseconds: Int32, unlessBusy: Bool = false
    ) async -> ReadResult? {
        if record.reading {
            if unlessBusy { return nil }
            await withCheckedContinuation { record.readWaiters.append($0) }
        }
        record.reading = true
        defer {
            if record.readWaiters.isEmpty { record.reading = false }
            else { record.readWaiters.removeFirst().resume() }
        }
        guard record.lifecycleFD >= 0 else { return .eof }
        let descriptor = record.lifecycleFD, carry = record.carry
        let (result, rest) = await Task.detached {
            Self.readLine(descriptor, timeoutMilliseconds: timeoutMilliseconds, carry: carry)
        }.value
        record.carry = rest
        return result
    }

    /// Reads up to a newline. On a timeout, the bytes read so far are
    /// returned as the carry (C63), not dropped.
    private static func readLine(
        _ descriptor: Int32, timeoutMilliseconds: Int32, carry: Data
    ) -> (ReadResult, Data) {
        var output = carry, remaining = timeoutMilliseconds
        let start = Date()
        while output.count <= 1 << 20 {
            var item = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let result = poll(&item, 1, remaining)
            if result == 0 { return (.timeout, output) }
            if result < 0 { if errno == EINTR { continue }; return (.eof, Data()) }
            var byte: UInt8 = 0
            let count = LibC.read(descriptor, &byte, 1)
            if count == 0 { return (.eof, Data()) }
            if count < 0 { if errno == EINTR { continue }; return (.eof, Data()) }
            if byte == 0x0a { return (.line(output), Data()) }
            output.append(byte)
            if timeoutMilliseconds > 0 {
                remaining = max(0, timeoutMilliseconds - Int32(Date().timeIntervalSince(start) * 1000))
            }
        }
        return (.eof, Data())
    }

    private static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = writeNoSignal(
                    descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 { if errno == EINTR { continue }; throw NetworkProviderError.system("write lifecycle", errno) }
                offset += count
            }
        }
    }

    private static func wait(_ pid: pid_t, milliseconds: Int32) -> Bool {
        reap(pid, milliseconds: milliseconds) != .running
    }

    /// How a helper ended, as `waitpid` says.
    enum Ending: Equatable {
        case running
        /// It exited with this status (WIFEXITED).
        case exited(Int32)
        /// A signal ended it (WTERMSIG). C57: the number is kept for the log.
        case signaled(Int32)
        /// Its status was reaped elsewhere (ECHILD).
        case reapedElsewhere
    }

    /// Waits up to MILLISECONDS for PID to end, and says how.
    static func reap(_ pid: pid_t, milliseconds: Int32) -> Ending {
        let iterations = max(1, milliseconds / 10)
        for _ in 0..<iterations {
            var status: Int32 = 0
            let value = waitpid(pid, &status, WNOHANG)
            if value == pid {
                // WIFEXITED / WEXITSTATUS, which Swift doesn't import.
                return status & 0x7f == 0 ? .exited((status >> 8) & 0xff) : .signaled(status & 0x7f)
            }
            if value < 0 && errno == ECHILD { return .reapedElsewhere }
            usleep(10_000)
        }
        return .running
    }

    private static func closeOnExec(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFD)
        guard flags >= 0, fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 else {
            throw NetworkProviderError.system("fcntl close-on-exec", errno)
        }
    }

    private static func spawnDuplicate(_ descriptor: Int32) throws -> Int32 {
        let value = fcntl(descriptor, F_DUPFD_CLOEXEC, 10)
        guard value >= 0 else { throw NetworkProviderError.system("duplicate spawn descriptor", errno) }
        return value
    }

    private static func secureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var value = stat()
        guard lstat(url.path, &value) == 0, (value.st_mode & S_IFMT) == S_IFDIR,
              value.st_uid == geteuid(), chmod(url.path, 0o700) == 0 else {
            throw NetworkProviderError.invalidActivation("unsafe diagnostics directory")
        }
    }

    private static func validateHelper(_ url: URL) throws {
        var value = stat()
        guard lstat(url.path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG,
              value.st_uid == geteuid(), (value.st_mode & 0o111) != 0 else {
            throw NetworkProviderError.invalidActivation("unsafe helper executable")
        }
    }

    private static func validate(_ value: NetworkActivation) throws {
        guard value.schemaVersion == 2, value.policySchemaVersion == 2,
              validIdentity(value.vmId), validIdentity(value.runId),
              value.specGeneration > 0, value.routeRevision > 0,
              validDigest(value.policyDigest),
              value.descriptors == NetworkDescriptorRoles(brokerChannel: (value.brokers ?? []).isEmpty ? nil : 5),
              value.brokers.map({ !$0.isEmpty && $0.count <= 8 }) ?? true,
              validIPv4(value.guest.ipv4), validIPv4(value.gateway.ipv4),
              value.guest.ipv4 != value.gateway.ipv4,
              validMAC(value.guest.mac), validMAC(value.gateway.mac),
              value.guest.mac.lowercased() != value.gateway.mac.lowercased() else {
            throw NetworkProviderError.invalidActivation("identity, endpoint, or descriptor")
        }
        guard (1...4096).contains(value.quotas.maxFlows),
              (1...256).contains(value.quotas.maxPendingDials),
              value.grants.count <= 8192, value.aliases.count <= 1024, value.publish.count <= 64,
              value.publish.allSatisfy({ $0.guestPort > 0 }),
              (1...64).contains(value.dns.maxAnswers),
              (1...5_000).contains(value.dns.queryTimeoutMilliseconds),
              (1...64).contains(value.dns.maxConcurrentLookups) else {
            throw NetworkProviderError.invalidActivation("quota")
        }
        try validatePrefixes(value.prohibitedPrefixes)
        try validatePrefixes(value.protectedPrefixes)
        try validatePrefixes(value.hostPrefixes)
        var grants: Set<String> = [], aliases: Set<String> = [], guestAliases: Set<String> = []
        for grant in value.grants {
            let target: String?
            switch grant.kind {
            case .hostService:
                target = grant.cidr == nil ? grant.address.flatMap { validIPv4($0) ? $0 : nil } : nil
            case .lan:
                target = grant.address == nil ? grant.cidr.flatMap { canonicalPrefix($0) ? $0 : nil } : nil
            }
            guard let target, grant.port > 0,
                  grants.insert("\(grant.kind.rawValue):\(grant.protocolName.rawValue):\(target):\(grant.port)")
                    .inserted else {
                throw NetworkProviderError.invalidActivation("unsupported or duplicate grant")
            }
        }
        for alias in value.aliases {
            let name = alias.name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !name.isEmpty, name.hasSuffix(".koala.internal"),
                  validIPv4(alias.guestAddress), validIPv4(alias.finalAddress),
                  aliases.insert(name).inserted,
                  guestAliases.insert(alias.guestAddress).inserted else {
                throw NetworkProviderError.invalidActivation("unsupported or duplicate alias")
            }
        }
        // B01A2: broker aliases share the alias pool and DNS namespace.
        for broker in value.brokers ?? [] {
            guard ConfigurationParser.validBrokerName(broker.name), validIPv4(broker.guestAddress),
                  aliases.insert(broker.name.lowercased() + ".broker.koala.internal").inserted,
                  guestAliases.insert(broker.guestAddress).inserted else {
                throw NetworkProviderError.invalidActivation("unsupported or duplicate broker")
            }
        }
        // W19B: domain grants, only with the internet off (koala-net checks again).
        if let domains = value.domains {
            var seen: Set<String> = []
            guard !domains.isEmpty, domains.count <= DomainName.maximumPairs, !value.internet else {
                throw NetworkProviderError.invalidActivation("domain grants")
            }
            for domain in domains {
                guard DomainName.isValidGrant(domain.name), domain.port > 0,
                      seen.insert("\(domain.name):\(domain.port)").inserted else {
                    throw NetworkProviderError.invalidActivation("unsupported or duplicate domain grant")
                }
            }
        }
    }

    private static func validatePrefixes(_ values: [String]) throws {
        guard values.count <= 1024 else { throw NetworkProviderError.invalidActivation("prefix quota") }
        for raw in values {
            let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, validIPv4(String(parts[0])),
                  let length = Int(parts[1]), (0...32).contains(length) else {
                throw NetworkProviderError.invalidActivation("unsupported prefix \(raw)")
            }
        }
    }

    /// `a.b.c.d/n` with no host bits set.
    private static func canonicalPrefix(_ raw: String) -> Bool {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        var address = in_addr()
        guard parts.count == 2, let length = Int(parts[1]), (0...32).contains(length),
              String(parts[0]).withCString({ inet_pton(AF_INET, $0, &address) == 1 }) else { return false }
        let value = UInt32(bigEndian: address.s_addr)
        let mask: UInt32 = length == 0 ? 0 : ~UInt32(0) << UInt32(32 - length)
        return value & ~mask == 0
    }

    private static func validIPv4(_ raw: String) -> Bool {
        var address = in_addr(); return raw.withCString { inet_pton(AF_INET, $0, &address) == 1 }
    }

    private static func validMAC(_ raw: String) -> Bool {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 6 && parts.allSatisfy { $0.count == 2 && UInt8($0, radix: 16) != nil }
    }

    private static func validIdentity(_ raw: String) -> Bool {
        guard (1...128).contains(raw.utf8.count), let first = raw.utf8.first,
              asciiAlphaNumeric(first) else { return false }
        return raw.utf8.allSatisfy { asciiAlphaNumeric($0) || [46, 95, 58, 45].contains($0) }
    }

    private static func asciiAlphaNumeric(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
    }

    private static func validDigest(_ raw: String) -> Bool {
        raw.utf8.count == 71 && raw.hasPrefix("sha256:")
            && raw.dropFirst(7).utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func positiveInteger(_ raw: Any?) -> UInt64? {
        guard let number = raw as? NSNumber,
              !isBooleanNumber(number),
              let value = UInt64(number.stringValue), value > 0 else { return nil }
        return value
    }
}

/// S02A2B2: what a helper lifecycle event may change, and the checked
/// transition `DedicatedNetworkSessionProvider` applies to each event line.
struct NetworkEventState: Equatable, Sendable {
    let runId: String
    let maxFlows: Int
    let requested: [NetworkPublishedPort]
    let phase: NetworkSessionPhase
    var lastSequence: UInt64
    var routeRevision: UInt64
    var activeFlows: Int
    var openedFlows: UInt64
    var closedFlows: UInt64
    var denialEvents: UInt64
    var published: [NetworkPublishedPort]
    var closeReason: String?
    /// W17C: the latest totals of a `counters` event.
    var counters = NetworkCounters.zero
    /// W08D3: the denial an accepted `frame-denied` event reports; nil for
    /// any other event.
    var denial: NetworkDenial? = nil

    /// Applies one event line and returns its kind; on any error the state
    /// is unchanged.
    mutating func apply(_ data: Data) throws -> String {
        guard data.count <= 1 << 20,
              let object = try BoundedJSON.object(data) as? [String: Any] else {
            throw NetworkProviderError.protocolViolation("event is not a bounded object")
        }
        let positive = DedicatedNetworkSessionProvider.positiveInteger
        let allowed: Set<String> = ["schemaVersion", "runId", "sequence", "kind", "routeRevision", "detail"]
        guard Set(object.keys).isSubset(of: allowed), object["schemaVersion"] as? Int == 1,
              object["runId"] as? String == runId,
              let sequence = positive(object["sequence"]),
              sequence == lastSequence + 1,
              let revision = positive(object["routeRevision"]),
              let kind = object["kind"] as? String,
              ["ready", "flow-open", "flow-close", "frame-denied", "suspended", "resumed", "closed", "counters"]
                .contains(kind),
              object["detail"] == nil || object["detail"] is [String: Any],
              kind == "resumed" ? revision > routeRevision : revision == routeRevision else {
            throw NetworkProviderError.protocolViolation("invalid event envelope")
        }
        guard kind != "ready" || (phase == .opened && sequence == 1),
              kind != "flow-open" || activeFlows < maxFlows,
              kind != "flow-close" || activeFlows > 0 else {
            throw NetworkProviderError.protocolViolation("invalid event transition")
        }
        var next = self
        next.denial = kind == "frame-denied" ? NetworkDenial(detail: object["detail"]) : nil
        if kind == "ready" {
            next.published = try DedicatedNetworkSessionProvider.boundListeners(
                (object["detail"] as? [String: Any])?["published"], requested: requested)
        }
        next.lastSequence = sequence; next.routeRevision = revision
        switch kind {
        case "flow-open": next.activeFlows += 1; next.openedFlows += 1
        case "flow-close": next.activeFlows = max(0, next.activeFlows - 1); next.closedFlows += 1
        case "frame-denied": next.denialEvents += 1
        case "counters":
            guard let counters = NetworkCounters.parse(object["detail"], after: counters) else {
                throw NetworkProviderError.protocolViolation("invalid counters")
            }
            next.counters = counters
        case "closed":
            next.activeFlows = 0
            if let detail = object["detail"] as? [String: Any] {
                let parts = [detail["reason"], detail["error"]].compactMap { $0 as? String }
                if !parts.isEmpty { next.closeReason = String(parts.joined(separator: ": ").prefix(600)) }
            }
        default: break
        }
        self = next
        return kind
    }
}
