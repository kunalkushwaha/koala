import KoalaSystem
import Foundation
import KoalaCore

// W08A2: producers that feed the spool from durable sources, and the audit
// projector. Each resumes from a cursor committed together with the data it
// covers, so a crash neither duplicates nor silently skips retained bytes.

/// Live runs (`Running`/`Degraded`) from the recovery inventory.
func liveRuns(_ store: StateStore) async throws -> [RecoveryRunSnapshot] {
    try await store.recoveryInventory().filter {
        [.running, .degraded].contains($0.vm.observedState)
    }
}

/// Tails each unterminated run's `serial.log` into its `serial` stream, using
/// the file offset as the source cursor. W10E: from `Starting` to
/// `Stopping`, and `drain(runID:)` reads the rest when a run terminates.
public actor SerialLogIngestor {
    private let store: StateStore
    private let spool: LogSpool
    private let serialPath: @Sendable (String) -> URL?
    private let maximumBytesPerTick: Int
    /// The highest offset offered by this process, per stream.
    private var offered: [String: Int64] = [:]
    public private(set) var anomalies = 0
    public static let maximumDrainBytes = 16 << 20

    /// `serialPath` maps a run ID to its `serial.log`.
    public init(store: StateStore, spool: LogSpool,
                maximumBytesPerTick: Int = 256 << 10,
                serialPath: @escaping @Sendable (String) -> URL?) {
        self.store = store; self.spool = spool; self.serialPath = serialPath
        self.maximumBytesPerTick = max(1, maximumBytesPerTick)
    }

    /// Returns the number of bytes offered.
    @discardableResult
    public func tick() async throws -> Int {
        var total = 0
        for item in try await store.recoveryInventory()
        where [.starting, .running, .degraded, .stopping].contains(item.vm.observedState) {
            total += try await ingest(vmID: item.vm.id, runID: item.run.id)
        }
        return total
    }

    /// W10E: everything the run's `serial.log` holds beyond what is
    /// committed, for a run that has just terminated (whatever its state).
    @discardableResult
    public func drain(runID: String) async throws -> Int {
        let vmID = try await store.run(id: runID).vmID
        var total = 0
        while total < Self.maximumDrainBytes {
            let read = try await ingest(vmID: vmID, runID: runID)
            if read == 0 { break }
            total += read
        }
        return total
    }

    /// One read of up to `maximumBytesPerTick` from the stream's cursor.
    private func ingest(vmID: String, runID: String) async throws -> Int {
        guard let url = serialPath(runID) else { return 0 }
        let stream = try await spool.createStream(
            vmID: vmID, runID: runID, executionID: nil, channel: .serial)
        let offset = max(stream.sourceCursor, offered[stream.id] ?? 0)
        guard let (bytes, size) = read(url, from: offset, limit: maximumBytesPerTick) else { return 0 }
        // The worker's mirror only grows. A shorter file is not this
        // run's console: stop rather than guess.
        guard size >= offset else { anomalies += 1; return 0 }
        guard !bytes.isEmpty else { return 0 }
        // One record per cursor: a piece commits together with the
        // offset it reaches, so a crash cannot leave bytes committed
        // behind an older cursor.
        var position = offset
        for start in stride(from: 0, to: bytes.count, by: LogRecordCodec.maximumPayloadBytes) {
            let piece = bytes.subdata(in: (bytes.startIndex + start)..<(bytes.startIndex + min(
                bytes.count, start + LogRecordCodec.maximumPayloadBytes)))
            position += Int64(piece.count)
            spool.offer(streamID: stream.id, bytes: piece, sourceCursor: position)
        }
        offered[stream.id] = position
        return bytes.count
    }

    private func read(_ url: URL, from offset: Int64, limit: Int) -> (Data, Int64)? {
        let descriptor = LibC.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ELOOP { anomalies += 1 }   // a symlink is never followed
            return nil
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid() else {
            anomalies += 1
            return nil
        }
        let size = Int64(info.st_size)
        guard size > offset else { return (Data(), size) }
        let count = Int(min(Int64(limit), size - offset))
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, off_t(offset)) }
        guard read >= 0 else { return nil }
        return (data.prefix(read), size)
    }
}

/// Projects terminal operations and executions into audit rows. The rows
/// and the advanced cursor commit in one transaction.
public actor AuditProjector {
    private let store: StateStore
    private let retention: TimeInterval
    private let now: @Sendable () -> Date
    public private(set) var skipped = 0

    public init(store: StateStore, retention: TimeInterval = 86_400,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store; self.retention = retention; self.now = now
    }

    /// Projects at most `limit` rows of each source; returns rows written.
    @discardableResult
    public func tick(limit: Int = 500) async throws -> Int {
        var written = 0
        let operations = try await store.unprojectedOperations(limit: limit)
        if !operations.isEmpty {
            let events = operations.flatMap { map($0) }
            try await commit(events, sources: operations.map { ("operation", $0.id) })
            written += events.count
        }
        let executions = try await store.unprojectedExecutions(limit: limit)
        if !executions.isEmpty {
            let events = executions.compactMap { map($0) }
            try await commit(events, sources: executions.map { ("execution", $0.id) })
            written += events.count
        }
        return written
    }

    private func commit(_ events: [AuditEventInput], sources: [(String, String)]) async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let current = now()
        try await store.projectAudit(
            events.map { ($0, UUID().uuidString.lowercased()) },
            sources: sources.map { (source: $0.0, id: $0.1) },
            at: formatter.string(from: current),
            retainUntil: formatter.string(from: current.addingTimeInterval(retention)))
    }

    /// An operation's VM: its column, or the `vmId` of its result (API
    /// operations such as `vm.create` and `job.run` record it there).
    private func vmID(_ operation: OperationSnapshot) -> String? {
        if let vmID = operation.vmID { return vmID }
        guard let json = operation.resultJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return nil
        }
        return object["vmId"] as? String
    }

    private func event(_ kind: AuditKind, _ operation: OperationSnapshot,
                       transition: String? = nil, errorCode: String? = nil,
                       grantDigest: String? = nil, count: Int64? = nil) -> AuditEventInput? {
        do {
            return try AuditEventInput(
                kind: kind, operationID: operation.id, vmID: vmID(operation), runID: operation.runID,
                transition: transition, errorCode: errorCode, grantDigest: grantDigest, count: count)
        } catch {
            // An ID outside the audit grammar is never stored; a bad error
            // code or result value is dropped rather than the whole fact.
            if errorCode != nil || grantDigest != nil || count != nil,
               let retry = event(kind, operation, transition: transition) {
                return retry
            }
            skipped += 1
            return nil
        }
    }

    /// W08D2: the result object of a succeeded operation.
    private func result(_ operation: OperationSnapshot) -> [String: Any] {
        guard let json = operation.resultJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return [:]
        }
        return object
    }

    /// W08D2: `vm.created` carries the first authority digest; `spec.updated`
    /// the new one, the new generation, and whether the grants changed.
    private func definitionEvent(_ operation: OperationSnapshot) -> AuditEventInput? {
        let object = result(operation)
        let digest = object["authorityDigest"] as? String
        guard operation.kind == "vm.spec" else {
            return event(.vmCreated, operation, grantDigest: digest)
        }
        let previous = object["previousAuthorityDigest"] as? String
        let transition = digest == nil || previous == nil ? nil
            : (digest == previous ? "grants-unchanged" : "grants-changed")
        let generation = (object["specGeneration"] as? NSNumber).map { $0.int64Value }
        return event(.specUpdated, operation, transition: transition, grantDigest: digest, count: generation)
    }

    func map(_ operation: OperationSnapshot) -> [AuditEventInput] {
        let unknown = operation.checkpoint == "termination-unknown"
        let succeeded = operation.state == .succeeded
        let code = operation.errorCode
        let kind: AuditKind?
        switch (operation.kind, succeeded) {
        case ("start", true): kind = .vmStarted
        case ("start", false): kind = unknown ? .vmTerminationUnknown : .vmFailed
        case ("stop", true), ("pressure-stop", true), ("cancel-start", true): kind = .vmStopped
        case ("reconcile", false) where !unknown: kind = .vmFailed
        case ("vm.create", true), ("vm.spec", true): return definitionEvent(operation).map { [$0] } ?? []
        case ("vm.remove", true): kind = .vmDeleted
        case ("job.run", _) where operation.checkpoint == "cleanup-complete": kind = .cleanupCompleted
        case (_, false) where unknown: kind = .vmTerminationUnknown
        case (_, false): kind = .operationFailed
        default: kind = nil
        }
        guard let kind else { return [] }
        let transition = kind == .operationFailed ? operation.kind : nil
        return event(kind, operation, transition: transition, errorCode: succeeded ? nil : code)
            .map { [$0] } ?? []
    }

    func map(_ execution: ExecutionSnapshot) -> AuditEventInput? {
        do {
            return try AuditEventInput(
                kind: .executionTerminal, operationID: execution.operationID,
                vmID: execution.vmID, runID: execution.runID, executionID: execution.id,
                transition: execution.reason?.rawValue,
                count: execution.exitCode.map(Int64.init) ?? execution.signal.map(Int64.init))
        } catch {
            skipped += 1
            return nil
        }
    }
}
