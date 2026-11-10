import Crypto
import Foundation
import KoalaCore

public enum WorkerExecutionKind: String, Codable, Sendable { case primary, exec }
public enum WorkerExecutionState: String, Codable, Sendable {
    case pending, running, completed, failed
}
public enum WorkerExecutionReason: String, Codable, Sendable {
    case exited, signaled, timedOut = "timed_out", cancelled, lost
    case startFailed = "start_failed"
}

public struct WorkerExecutionSpec: Codable, Equatable, Sendable {
    public let argv: [String]
    public let environment: [String: String]
    public let cwd: String?
    public let user: String?
    public let terminal: Bool

    public init(
        argv: [String], environment: [String: String] = [:], cwd: String? = nil,
        user: String? = nil, terminal: Bool = false
    ) {
        self.argv = argv; self.environment = environment; self.cwd = cwd
        self.user = user; self.terminal = terminal
    }

    public func canonicalData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public func digest() throws -> String {
        SHA256.hash(data: try canonicalData())
            .map { String(format: "%02x", $0) }.joined()
    }
}

public struct WorkerExecutionRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let operation: String
    public let runId: String
    public let executionId: String
    public let kind: WorkerExecutionKind
    public let requestDigest: String
    public let nonce: String
    public let proof: String
    public let spec: WorkerExecutionSpec?

    public init(
        operation: String, runId: String, executionId: String,
        kind: WorkerExecutionKind, requestDigest: String, nonce: String,
        proof: String, spec: WorkerExecutionSpec?
    ) {
        self.schemaVersion = 1; self.type = "execution-request"
        self.operation = operation; self.runId = runId; self.executionId = executionId
        self.kind = kind; self.requestDigest = requestDigest; self.nonce = nonce
        self.proof = proof; self.spec = spec
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, type, operation, runId, executionId, kind
        case requestDigest, nonce, proof, spec
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(type, forKey: .type)
        try values.encode(operation, forKey: .operation)
        try values.encode(runId, forKey: .runId)
        try values.encode(executionId, forKey: .executionId)
        try values.encode(kind, forKey: .kind)
        try values.encode(requestDigest, forKey: .requestDigest)
        try values.encode(nonce, forKey: .nonce)
        try values.encode(proof, forKey: .proof)
        try values.encode(spec, forKey: .spec)
    }
}

public struct WorkerExecutionStatus: Codable, Equatable, Sendable {
    public let executionId: String
    public let requestDigest: String
    public let kind: WorkerExecutionKind
    public let state: WorkerExecutionState
    public let reason: WorkerExecutionReason?
    public let exitCode: Int32?
    public let signal: Int32?
    public let observedAt: String?
    public let lastJournalSequence: UInt64
    /// W10B: the guest's errno for a `start_failed` result, when this worker
    /// saw it (not journaled: a recovered result has none). Absent from the
    /// encoding when nil, so other responses are byte-identical.
    public let startErrno: Int32?

    public init(
        executionId: String, requestDigest: String, kind: WorkerExecutionKind,
        state: WorkerExecutionState, reason: WorkerExecutionReason?,
        exitCode: Int32?, signal: Int32?, observedAt: String?,
        lastJournalSequence: UInt64, startErrno: Int32? = nil
    ) {
        self.executionId = executionId; self.requestDigest = requestDigest
        self.kind = kind; self.state = state; self.reason = reason
        self.exitCode = exitCode; self.signal = signal; self.observedAt = observedAt
        self.lastJournalSequence = lastJournalSequence; self.startErrno = startErrno
    }

    enum CodingKeys: String, CodingKey {
        case executionId, requestDigest, kind, state, reason, exitCode, signal
        case observedAt, lastJournalSequence, startErrno
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(executionId, forKey: .executionId)
        try values.encode(requestDigest, forKey: .requestDigest)
        try values.encode(kind, forKey: .kind)
        try values.encode(state, forKey: .state)
        try values.encode(reason, forKey: .reason)
        try values.encode(exitCode, forKey: .exitCode)
        try values.encode(signal, forKey: .signal)
        try values.encode(observedAt, forKey: .observedAt)
        try values.encode(lastJournalSequence, forKey: .lastJournalSequence)
        try values.encodeIfPresent(startErrno, forKey: .startErrno)
    }
}

public struct WorkerExecutionResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let runId: String
    public let workerInstanceId: String
    public let nonce: String
    public let proof: String
    public let protocolVersion: WorkerProtocolVersion
    public let status: WorkerExecutionStatus

    enum CodingKeys: String, CodingKey {
        case schemaVersion, type, runId, workerInstanceId, nonce, proof
        case protocolVersion = "protocol"
        case status
    }

    public init(
        runId: String, workerInstanceId: String, nonce: String, proof: String,
        status: WorkerExecutionStatus
    ) {
        self.schemaVersion = 1; self.type = "execution-response"
        self.runId = runId; self.workerInstanceId = workerInstanceId
        self.nonce = nonce; self.proof = proof
        self.protocolVersion = .init(major: 1, minor: 2); self.status = status
    }
}

public enum GuestExecutionObservation: Equatable, Sendable {
    case unknown
    case running(observedAt: String)
    case exited(code: Int32, observedAt: String)
    case signaled(signal: Int32, observedAt: String)
    /// W10B: `errno` is the guest's `v1 start_failed <errno>`.
    case startFailed(observedAt: String, errno: Int32? = nil)
}

public enum GuestExecutionDispatchError: Error, Equatable, Sendable {
    case definitelyNotStarted
    case outcomeUnknown
}

public struct GuestExecutionCancellationResult: Sendable {
    public let observation: GuestExecutionObservation
    public let killSent: Bool

    public init(observation: GuestExecutionObservation, killSent: Bool) {
        self.observation = observation; self.killSent = killSent
    }
}

public protocol GuestExecutionBackend: Sendable {
    func start(
        executionID: String, kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> GuestExecutionObservation
    func query(executionID: String) async throws -> GuestExecutionObservation
    func cancel(
        executionID: String, graceNanoseconds: UInt64
    ) async throws -> GuestExecutionCancellationResult
}

public extension GuestExecutionBackend {
    func cancel(
        executionID: String, graceNanoseconds: UInt64
    ) async throws -> GuestExecutionCancellationResult {
        throw GuestExecutionDispatchError.outcomeUnknown
    }
}

public protocol GuestExecutionStreamBinding: Sendable {
    func bind(streamHub: ExecutionStreamHub) async throws
}

public struct UnavailableGuestExecutionBackend: GuestExecutionBackend {
    public init() {}
    public func start(
        executionID: String, kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> GuestExecutionObservation { .unknown }
    public func query(executionID: String) async throws -> GuestExecutionObservation { .unknown }
}

public actor WorkerExecutionEngine {
    private struct Entry: Sendable {
        let id: String
        let digest: String
        let kind: WorkerExecutionKind
        var state: WorkerExecutionState
        var reason: WorkerExecutionReason?
        var exitCode: Int32?
        var signal: Int32?
        var observedAt: String?
        var startErrno: Int32? = nil
    }

    private let journal: WorkerJournal
    private let backend: any GuestExecutionBackend
    private let streamHub: ExecutionStreamHub?
    private var entries: [String: Entry]
    private var finishedStreams: Set<String> = []
    private var observationTasks: [String: Task<Void, Never>] = [:]
    private var cancellationTasks: [
        String: Task<GuestExecutionCancellationResult, Error>
    ] = [:]
    private let cancellationGraceNanoseconds: UInt64

    public init(
        journal: WorkerJournal, backend: any GuestExecutionBackend,
        streamHub: ExecutionStreamHub? = nil,
        cancellationGraceNanoseconds: UInt64 = 2_000_000_000
    ) throws {
        self.journal = journal; self.backend = backend; self.streamHub = streamHub
        self.cancellationGraceNanoseconds = cancellationGraceNanoseconds
        self.entries = try Self.recover(journal.records)
    }

    public func start(
        executionID: String, kind: WorkerExecutionKind,
        requestDigest: String, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        try Self.validate(
            executionID: executionID, requestDigest: requestDigest, spec: spec)
        guard try spec.digest() == requestDigest else {
            throw WorkerError.invalidPlan("execution request digest")
        }
        if let existing = entries[executionID] {
            return try await repeated(existing, requestDigest: requestDigest, kind: kind)
        }
        try await streamHub?.register(
            executionID: executionID, mode: spec.terminal ? .pty : .pipes)
        // C14: registering suspends; an abandon, a cancel or another start
        // of this ID may have run meanwhile. A fenced execution's stream
        // ends with its result.
        if let existing = entries[executionID] {
            let result = try await repeated(existing, requestDigest: requestDigest, kind: kind)
            await publishTerminal(result)
            return result
        }
        do {
            try journal.append(
                kind: "execution-intent",
                payload: [
                    "executionId": executionID, "requestDigest": requestDigest,
                    "kind": kind.rawValue,
                ], durable: true)
        } catch WorkerError.journalFull {
            // C43 (#427): nothing was asked of the guest, so this execution
            // definitely didn't start. Answering that at once (not journaled:
            // there is no room) ends the caller's wait, where a thrown error
            // left it pending for ever.
            try? FileHandle.standardError.write(contentsOf: Data(
                "koala-worker: the run journal is full; execution \(executionID) not started\n".utf8))
            let entry = Entry(
                id: executionID, digest: requestDigest, kind: kind, state: .failed,
                reason: .startFailed, exitCode: nil, signal: nil,
                observedAt: Self.timestamp())
            entries[executionID] = entry
            let result = status(entry)
            await publishTerminal(result)
            return result
        }
        FaultPoints.hit("worker.execution-intent")  // S04A2A: before the guest is asked
        let entry = Entry(
            id: executionID, digest: requestDigest, kind: kind, state: .pending,
            reason: nil, exitCode: nil, signal: nil, observedAt: nil)
        entries[executionID] = entry
        do {
            let result = try await apply(
                try await backend.start(
                    executionID: executionID, kind: kind, spec: spec), to: entry)
            if result.state == .running {
                startObservation(executionID: executionID, requestDigest: requestDigest)
            }
            return result
        } catch GuestExecutionDispatchError.definitelyNotStarted {
            return try await recordResult(
                entry, state: .failed, reason: .startFailed,
                exitCode: nil, signal: nil, observedAt: Self.timestamp())
        } catch {
            return status(entry)
        }
    }

    public func query(
        executionID: String, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        guard let entry = entries[executionID], entry.digest == requestDigest else {
            throw WorkerError.invalidPlan("unknown execution identity")
        }
        let result = try await reconcile(entry)
        if result.state == .running {
            startObservation(executionID: executionID, requestDigest: requestDigest)
        }
        return result
    }

    /// C14: for an execution this worker has, a query. For one it never
    /// received, a fence: it is journaled as never started (`start_failed`)
    /// before the answer, and a start that arrives later gets that answer.
    /// Requests are served in arrival order, so a start already sent is
    /// served first.
    public func abandon(
        executionID: String, kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        guard let entry = entries[executionID] else {
            return try fence(
                executionID: executionID, kind: kind, requestDigest: requestDigest,
                reason: .startFailed)
        }
        guard entry.digest == requestDigest, entry.kind == kind else {
            throw WorkerError.invalidPlan("unknown execution identity")
        }
        let result = try await reconcile(entry)
        if result.state == .running {
            startObservation(executionID: executionID, requestDigest: requestDigest)
        }
        return result
    }

    /// Cancelling an execution this worker never received fences it (C14):
    /// it is recorded as cancelled, and never started.
    public func cancel(
        executionID: String, kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        guard let entry = entries[executionID] else {
            return try fence(
                executionID: executionID, kind: kind, requestDigest: requestDigest,
                reason: .cancelled)
        }
        guard entry.digest == requestDigest, entry.kind == kind else {
            throw WorkerError.invalidPlan("unknown execution identity")
        }
        if [.completed, .failed].contains(entry.state) { return status(entry) }
        let task: Task<GuestExecutionCancellationResult, Error>
        if let existing = cancellationTasks[executionID] { task = existing }
        else {
            try journal.append(
                kind: "execution-cancel-term",
                payload: ["executionId": executionID, "requestDigest": requestDigest],
                durable: true)
            let backend = self.backend
            let journal = self.journal
            let grace = cancellationGraceNanoseconds
            task = Task {
                let result = try await backend.cancel(
                    executionID: executionID, graceNanoseconds: grace)
                if result.killSent {
                    try journal.append(
                        kind: "execution-cancel-kill",
                        payload: [
                            "executionId": executionID,
                            "requestDigest": requestDigest,
                        ], durable: true)
                }
                return result
            }
            cancellationTasks[executionID] = task
        }
        defer { cancellationTasks.removeValue(forKey: executionID) }
        let cancellation = try await task.value
        return try await apply(cancellation.observation, to: entry)
    }

    private func startObservation(executionID: String, requestDigest: String) {
        guard observationTasks[executionID] == nil else { return }
        observationTasks[executionID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled, let self else { return }
                if await self.observeTerminal(
                    executionID: executionID, requestDigest: requestDigest) { return }
            }
        }
    }

    private func observeTerminal(
        executionID: String, requestDigest: String
    ) async -> Bool {
        guard let entry = entries[executionID], entry.digest == requestDigest else {
            observationTasks.removeValue(forKey: executionID)
            return true
        }
        if [.completed, .failed].contains(entry.state) {
            observationTasks.removeValue(forKey: executionID)
            return true
        }
        do {
            let result = try await apply(
                try await backend.query(executionID: executionID), to: entry)
            if [.completed, .failed].contains(result.state) {
                observationTasks.removeValue(forKey: executionID)
                return true
            }
        } catch {
            // A transient query failure cannot establish a terminal result.
        }
        return false
    }

    /// A start of an execution this worker already has: answered, never
    /// started again.
    private func repeated(
        _ existing: Entry, requestDigest: String, kind: WorkerExecutionKind
    ) async throws -> WorkerExecutionStatus {
        guard existing.digest == requestDigest, existing.kind == kind else {
            throw WorkerError.invalidPlan("execution identity conflict")
        }
        return try await reconcile(existing)
    }

    /// Records an execution this worker never received as ended without
    /// starting. No `await` between the lookup and the record, so nothing
    /// can start it in between.
    private func fence(
        executionID: String, kind: WorkerExecutionKind, requestDigest: String,
        reason: WorkerExecutionReason
    ) throws -> WorkerExecutionStatus {
        try Self.validateIdentity(executionID: executionID, requestDigest: requestDigest)
        let observedAt = Self.timestamp()
        try journal.append(
            kind: "execution-abandoned",
            payload: [
                "executionId": executionID, "requestDigest": requestDigest,
                "kind": kind.rawValue, "reason": reason.rawValue,
                "observedAt": observedAt,
            ], durable: true)
        let entry = Entry(
            id: executionID, digest: requestDigest, kind: kind, state: .failed,
            reason: reason, exitCode: nil, signal: nil, observedAt: observedAt)
        entries[executionID] = entry
        return status(entry)
    }

    private func publishTerminal(_ result: WorkerExecutionStatus) async {
        guard [.completed, .failed].contains(result.state), let streamHub,
              !finishedStreams.contains(result.executionId) else { return }
        do {
            try await streamHub.finish(executionID: result.executionId, result: result)
            finishedStreams.insert(result.executionId)
        } catch {
            // The journaled result remains authoritative.
        }
    }

    private func reconcile(_ entry: Entry) async throws -> WorkerExecutionStatus {
        if [.completed, .failed].contains(entry.state) { return status(entry) }
        do { return try await apply(try await backend.query(executionID: entry.id), to: entry) }
        catch { return status(entry) }
    }

    private func apply(
        _ observation: GuestExecutionObservation, to entry: Entry
    ) async throws -> WorkerExecutionStatus {
        switch observation {
        case .unknown: return status(entry)
        case .running(let observedAt):
            if entry.state == .running { return status(entry) }
            guard entry.state == .pending else { return status(entry) }
            try journal.append(
                kind: "execution-started",
                payload: [
                    "executionId": entry.id, "requestDigest": entry.digest,
                    "observedAt": observedAt,
                ], durable: true)
            FaultPoints.hit("worker.execution-started")
            var updated = entry; updated.state = .running; updated.observedAt = observedAt
            entries[entry.id] = updated
            return status(updated)
        case .exited(let code, let observedAt):
            return try await recordResult(
                entry, state: .completed, reason: .exited,
                exitCode: code, signal: nil, observedAt: observedAt)
        case .signaled(let signal, let observedAt):
            return try await recordResult(
                entry, state: .completed, reason: .signaled,
                exitCode: nil, signal: signal, observedAt: observedAt)
        case .startFailed(let observedAt, let errno):
            return try await recordResult(
                entry, state: .failed, reason: .startFailed,
                exitCode: nil, signal: nil, observedAt: observedAt, startErrno: errno)
        }
    }

    private func recordResult(
        _ entry: Entry, state: WorkerExecutionState, reason: WorkerExecutionReason,
        exitCode: Int32?, signal: Int32?, observedAt: String, startErrno: Int32? = nil
    ) async throws -> WorkerExecutionStatus {
        guard let current = entries[entry.id], current.digest == entry.digest,
              current.kind == entry.kind else {
            throw WorkerError.invalidPlan("execution result identity")
        }
        if [.completed, .failed].contains(current.state) { return status(current) }
        try journal.append(
            kind: "execution-result",
            payload: [
                "executionId": current.id, "requestDigest": current.digest,
                "state": state.rawValue, "reason": reason.rawValue,
                "exitCode": exitCode.map(String.init) ?? "null",
                "signal": signal.map(String.init) ?? "null",
                "observedAt": observedAt,
            ], durable: true)
        FaultPoints.hit("worker.execution-result")  // journaled, not yet answered
        var updated = current; updated.state = state; updated.reason = reason
        updated.exitCode = exitCode; updated.signal = signal; updated.observedAt = observedAt
        updated.startErrno = startErrno
        entries[entry.id] = updated
        let result = status(updated)
        if let streamHub, !finishedStreams.contains(entry.id) {
            do {
                try await streamHub.finish(executionID: entry.id, result: result)
                finishedStreams.insert(entry.id)
            } catch {
                // The journaled result remains authoritative if the live stream was lost.
            }
        }
        return result
    }

    private func status(_ entry: Entry) -> WorkerExecutionStatus {
        WorkerExecutionStatus(
            executionId: entry.id, requestDigest: entry.digest, kind: entry.kind,
            state: entry.state, reason: entry.reason, exitCode: entry.exitCode,
            signal: entry.signal, observedAt: entry.observedAt,
            lastJournalSequence: journal.highWater, startErrno: entry.startErrno)
    }

    private static func recover(
        _ records: [WorkerJournalRecord]
    ) throws -> [String: Entry] {
        var entries: [String: Entry] = [:]
        for record in records {
            let payload = record.payload
            switch record.kind {
            case "execution-intent":
                guard payload.count == 3,
                      let id = payload["executionId"], let digest = payload["requestDigest"],
                      let kindRaw = payload["kind"],
                      let kind = WorkerExecutionKind(rawValue: kindRaw),
                      entries[id] == nil else {
                    throw WorkerError.invalidPlan("invalid execution journal intent")
                }
                entries[id] = Entry(
                    id: id, digest: digest, kind: kind, state: .pending,
                    reason: nil, exitCode: nil, signal: nil, observedAt: nil)
            case "execution-started":
                guard payload.count == 3, let id = payload["executionId"],
                      let digest = payload["requestDigest"],
                      let observedAt = payload["observedAt"],
                      var entry = entries[id], entry.digest == digest,
                      entry.state == .pending else {
                    throw WorkerError.invalidPlan("invalid execution journal start")
                }
                entry.state = .running; entry.observedAt = observedAt; entries[id] = entry
            case "execution-result":
                guard payload.count == 7, let id = payload["executionId"],
                      let digest = payload["requestDigest"],
                      let stateRaw = payload["state"],
                      let state = WorkerExecutionState(rawValue: stateRaw),
                      let reasonRaw = payload["reason"],
                      let reason = WorkerExecutionReason(rawValue: reasonRaw),
                      let observedAt = payload["observedAt"], var entry = entries[id],
                      entry.digest == digest, ![.completed, .failed].contains(entry.state),
                      [.completed, .failed].contains(state),
                      reason != .lost,
                      (state == .completed) == [.exited, .signaled].contains(reason),
                      let exitValue = Self.optionalInt32Strict(payload["exitCode"]),
                      let signalValue = Self.optionalInt32Strict(payload["signal"]),
                      (reason == .exited) == (exitValue.value != nil),
                      (reason == .signaled) == (signalValue.value != nil) else {
                    throw WorkerError.invalidPlan("invalid execution journal result")
                }
                entry.state = state; entry.reason = reason
                entry.exitCode = exitValue.value
                entry.signal = signalValue.value
                entry.observedAt = observedAt; entries[id] = entry
            case "execution-abandoned":
                // C14: the first and only record of an execution never received.
                guard payload.count == 5,
                      let id = payload["executionId"], let digest = payload["requestDigest"],
                      let kindRaw = payload["kind"],
                      let kind = WorkerExecutionKind(rawValue: kindRaw),
                      let reasonRaw = payload["reason"],
                      let reason = WorkerExecutionReason(rawValue: reasonRaw),
                      [.startFailed, .cancelled].contains(reason),
                      let observedAt = payload["observedAt"],
                      entries[id] == nil else {
                    throw WorkerError.invalidPlan("invalid execution journal abandon")
                }
                entries[id] = Entry(
                    id: id, digest: digest, kind: kind, state: .failed,
                    reason: reason, exitCode: nil, signal: nil, observedAt: observedAt)
            default: continue
            }
        }
        return entries
    }

    private struct OptionalInt32Value { let value: Int32? }

    private static func optionalInt32Strict(_ value: String?) -> OptionalInt32Value? {
        guard let value else { return nil }
        if value == "null" { return OptionalInt32Value(value: nil) }
        guard let parsed = Int32(value) else { return nil }
        return OptionalInt32Value(value: parsed)
    }

    private static func validateIdentity(executionID: String, requestDigest: String) throws {
        guard let uuid = UUID(uuidString: executionID),
              uuid.uuidString.lowercased() == executionID,
              requestDigest.utf8.count == 64,
              requestDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw WorkerError.invalidPlan("execution request bounds") }
    }

    private static func validate(
        executionID: String, requestDigest: String, spec: WorkerExecutionSpec
    ) throws {
        try validateIdentity(executionID: executionID, requestDigest: requestDigest)
        guard (1...256).contains(spec.argv.count),
              spec.argv.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 && !$0.contains("\0") }),
              spec.argv.reduce(0, { $0 + $1.utf8.count }) <= 64 << 10,
              spec.environment.count <= 256,
              spec.environment.allSatisfy({ key, value in
                  !key.isEmpty && key.utf8.count <= 256 && !key.contains("=")
                    && !key.contains("\0") && value.utf8.count <= 16 << 10
                    && !value.contains("\0")
              }),
              spec.environment.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count })
                <= 256 << 10,
              spec.cwd.map({ $0.hasPrefix("/") && $0.utf8.count <= 4096 && !$0.contains("\0") })
                ?? true,
              spec.user.map({ !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains("\0") })
                ?? true else {
            throw WorkerError.invalidPlan("execution request bounds")
        }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
