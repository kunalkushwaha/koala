import Darwin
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

/// Tails each live run's `serial.log` into its `serial` stream, using the
/// file offset as the source cursor.
public actor SerialLogIngestor {
    private let store: StateStore
    private let spool: LogSpool
    private let serialPath: @Sendable (RecoveryRunSnapshot) -> URL?
    private let maximumBytesPerTick: Int
    /// The highest offset offered by this process, per stream.
    private var offered: [String: Int64] = [:]
    public private(set) var anomalies = 0

    public init(store: StateStore, spool: LogSpool,
                maximumBytesPerTick: Int = 256 << 10,
                serialPath: @escaping @Sendable (RecoveryRunSnapshot) -> URL?) {
        self.store = store; self.spool = spool; self.serialPath = serialPath
        self.maximumBytesPerTick = max(1, maximumBytesPerTick)
    }

    /// Returns the number of bytes offered.
    @discardableResult
    public func tick() async throws -> Int {
        var total = 0
        for item in try await liveRuns(store) {
            guard let url = serialPath(item) else { continue }
            let stream = try await spool.createStream(
                vmID: item.vm.id, runID: item.run.id, executionID: nil, channel: .serial)
            let offset = max(stream.sourceCursor, offered[stream.id] ?? 0)
            guard let (bytes, size) = read(url, from: offset, limit: maximumBytesPerTick) else {
                continue
            }
            // The worker's mirror only grows. A shorter file is not this
            // run's console: stop rather than guess.
            guard size >= offset else { anomalies += 1; continue }
            guard !bytes.isEmpty else { continue }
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
            total += bytes.count
        }
        return total
    }

    private func read(_ url: URL, from offset: Int64, limit: Int) -> (Data, Int64)? {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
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
                       transition: String? = nil, errorCode: String? = nil) -> AuditEventInput? {
        do {
            return try AuditEventInput(
                kind: kind, operationID: operation.id, vmID: vmID(operation), runID: operation.runID,
                transition: transition, errorCode: errorCode)
        } catch {
            // An ID outside the audit grammar is never stored; a bad error
            // code is dropped rather than the whole fact.
            if errorCode != nil, let retry = event(kind, operation, transition: transition) {
                return retry
            }
            skipped += 1
            return nil
        }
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
        case ("vm.create", true): kind = .vmCreated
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
