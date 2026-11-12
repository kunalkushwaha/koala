import Crypto
import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore
import KoalaManager
import KoalaWorker

public enum ExecutionServiceError: Error, Equatable, Sendable {
    case invalidArgument
    /// W10B: an invalid process, with the reason (`INVALID_ARGUMENT`).
    case invalidRequest(String)
    case invalidState
    case conflict
    case guestUnavailable
    /// C46 (#451): the run's journal can't be read, so no execution can be
    /// recorded until the VM is started again.
    case journalUnreadable
    case startFailed
    case resourceExhausted
    case idempotencyConflict
    case notFound
}

public struct ExecutionReceipt: Codable, Equatable, Sendable {
    public let operationId: String
    public let executionId: String
    public let state: String
    public let replayed: Bool
}

/// C33: a job's primary execution before it has a row: what the job says.
public struct JobExecutionStand: Sendable {
    public let vmID: String, runID: String, operationID: String
    /// `pending` while the job runs; else how the job ended (`failed`, `cancelled`).
    public let state: String
    /// The job's error code, when it ended without its command.
    public let reason: String?
    public let finishedAt: String?

    public init(vmID: String, runID: String, operationID: String, state: String, reason: String?, finishedAt: String?) {
        self.vmID = vmID; self.runID = runID; self.operationID = operationID
        self.state = state; self.reason = reason; self.finishedAt = finishedAt
    }
}

public struct ExecutionView: Codable, Equatable, Sendable {
    public let executionId: String
    public let vmId: String
    public let runId: String
    public let operationId: String
    public let kind: String
    public let state: String
    public let reason: String?
    public let exitCode: Int32?
    public let signal: Int32?
    public let deadlineAt: String?
    public let startedAt: String?
    public let finishedAt: String?
    public let logsTruncated: Bool
    public let vmStoppedForEnforcement: Bool

    enum CodingKeys: String, CodingKey {
        case executionId, vmId, runId, operationId, kind, state, reason
        case exitCode, signal, deadlineAt, startedAt, finishedAt
        case logsTruncated, vmStoppedForEnforcement
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(executionId, forKey: .executionId)
        try values.encode(vmId, forKey: .vmId)
        try values.encode(runId, forKey: .runId)
        try values.encode(operationId, forKey: .operationId)
        try values.encode(kind, forKey: .kind)
        try values.encode(state, forKey: .state)
        try values.encode(reason, forKey: .reason)
        try values.encode(exitCode, forKey: .exitCode)
        try values.encode(signal, forKey: .signal)
        try values.encode(deadlineAt, forKey: .deadlineAt)
        try values.encode(startedAt, forKey: .startedAt)
        try values.encode(finishedAt, forKey: .finishedAt)
        try values.encode(logsTruncated, forKey: .logsTruncated)
        try values.encode(vmStoppedForEnforcement, forKey: .vmStoppedForEnforcement)
    }
}

public actor ExecutionService: LocalWebSocketAttaching {
    private let store: StateStore
    private let lifecycle: LifecycleManager
    private let metadata: any ImageProcessMetadataProviding
    private let worker: any WorkerExecutionCommunicating
    private let streams: any WorkerStreamConnecting
    private let enforcer: ExecutionEnforcer
    /// B01A2b: the run's broker-grant environment, if any.
    private let brokerEnvironment: (@Sendable (String) async -> [String: String])?
    /// C32: cancels the job whose primary is this execution when the
    /// execution hasn't started yet (no row); nil when there is no such job.
    private let cancelPendingJob: (@Sendable (String) async throws -> ExecutionCancellationReceipt?)?
    /// C33: the job's view of an execution that has no row (nil: no such job).
    private let pendingJob: (@Sendable (String) async throws -> JobExecutionStand?)?
    private let dispatches: ExecutionDispatches
    /// C20: told the error behind every `RESOURCE_EXHAUSTED` this service
    /// answers for an error it doesn't name (the daemon writes it to its log).
    /// C42: and behind every `GUEST_UNAVAILABLE` an execution gets.
    private let report: @Sendable (String) -> Void

    public init(
        store: StateStore, lifecycle: LifecycleManager,
        metadata: any ImageProcessMetadataProviding,
        worker: any WorkerExecutionCommunicating = UnixWorkerExecutionClient(),
        streams: any WorkerStreamConnecting = UnixWorkerStreamClient(),
        enforcer: ExecutionEnforcer? = nil,
        brokerEnvironment: (@Sendable (String) async -> [String: String])? = nil,
        cancelPendingJob: (@Sendable (String) async throws -> ExecutionCancellationReceipt?)? = nil,
        pendingJob: (@Sendable (String) async throws -> JobExecutionStand?)? = nil,
        dispatches: ExecutionDispatches = .shared,
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store; self.lifecycle = lifecycle
        self.metadata = metadata; self.worker = worker; self.streams = streams
        self.brokerEnvironment = brokerEnvironment
        self.cancelPendingJob = cancelPendingJob
        self.pendingJob = pendingJob
        self.dispatches = dispatches
        self.report = report
        self.enforcer = enforcer ?? ExecutionEnforcer(
            store: store, lifecycle: lifecycle, worker: worker, dispatches: dispatches)
    }

    public func create(
        vmID: String, input: AdditionalExecutionInput,
        idempotencyKey: String?, now: Date = Date(),
        executionID: String = UUID().uuidString.lowercased(),
        operationID: String = UUID().uuidString.lowercased()
    ) async throws -> ExecutionReceipt {
        guard !vmID.isEmpty, !input.runID.isEmpty else {
            throw ExecutionServiceError.invalidArgument
        }
        if let timeout = input.timeoutSeconds, !(1...604_800).contains(timeout) {
            throw ExecutionServiceError.invalidArgument
        }
        do {
            try await enforcer.rescan()
            let receipt = try await lifecycle.withReadyWorker(
                vmID: vmID, runID: input.runID
            ) { [store, metadata, worker, brokerEnvironment, dispatches] vm, run, handle in
                if vm.mode == .job {
                    guard try await store.primaryExecution(runID: run.id)?.state == .running
                    else { throw ExecutionServiceError.invalidState }
                }
                let resolved = try await Self.resolve(
                    vm: vm, run: run, input: input, store: store, metadata: metadata,
                    brokerEnvironment: brokerEnvironment)
                let canonical = try resolved.canonicalData()
                let digest = try resolved.digest()
                let timestamp = Self.timestamp(now)
                let deadline = input.timeoutSeconds.map {
                    Self.timestamp(now.addingTimeInterval(TimeInterval($0)))
                }
                // C14: marked as being sent from before its acceptance commits
                // until the worker has answered, so the reconciler never
                // abandons it in between.
                dispatches.begin(executionID)
                defer { dispatches.end(executionID) }
                let accepted = try await store.beginExecution(ExecutionAcceptance(
                    id: executionID, vmID: vm.id, runID: run.id,
                    operationID: operationID, kind: .exec,
                    canonicalRequest: canonical, requestDigest: digest,
                    createdAt: timestamp, deadlineAt: deadline,
                    readyGuestChannel: true,
                    idempotencyScope: idempotencyKey.map { _ in "execution:\(vm.id)" },
                    idempotencyKey: idempotencyKey))
                if accepted.execution.state == .pending || accepted.execution.state == .running {
                    let status: WorkerExecutionStatus?
                    do {
                        status = accepted.replayed
                            ? try await worker.query(
                                handle, executionID: accepted.execution.id,
                                kind: .exec, requestDigest: digest)
                            : try await worker.start(
                                handle, executionID: accepted.execution.id,
                                kind: .exec, spec: resolved)
                    } catch {
                        // Acceptance is durable. A lost transport receipt is reconciled by W01A.
                        // C45 (#441): the log says why, since the CLI only sees the outcome.
                        report("execution \(accepted.execution.id) in VM \(vmID): no receipt "
                               + "from the worker (\(error)); left for reconciliation")
                        status = nil
                    }
                    if let status {
                        _ = try await Self.persist(
                            status, store: store, now: now,
                            keyed: idempotencyKey != nil)
                    }
                }
                let current = try await store.execution(id: accepted.execution.id)
                return ExecutionReceipt(
                    operationId: accepted.operation.id,
                    executionId: current.id, state: current.state.rawValue,
                    replayed: accepted.replayed)
            }
            try await enforcer.rescan()
            return receipt
        } catch let error as ExecutionServiceError { throw error }
        catch StateStoreError.idempotencyConflict {
            throw ExecutionServiceError.idempotencyConflict
        } catch StateStoreError.notFound { throw ExecutionServiceError.notFound }
        catch StateStoreError.invalidState { throw ExecutionServiceError.invalidState }
        catch ManagerError.operationInProgress { throw ExecutionServiceError.conflict }
        catch let error as ManagerError {
            // S04A2A: a keyed retry of an execution already accepted gets its
            // original receipt, even with the VM's worker gone. Only a match
            // is answered: an ended run's broker environment is gone, so a
            // mismatch here proves nothing, and keeps the error it had.
            if let idempotencyKey, let replay = try? await replayAccepted(
                vmID: vmID, input: input, idempotencyKey: idempotencyKey, now: now) {
                return replay
            }
            // C42 (#426): the API names no cause, so the log does.
            report("an execution in VM \(vmID) failed with GUEST_UNAVAILABLE: \(error)")
            if case .journal = error { throw ExecutionServiceError.journalUnreadable }
            throw ExecutionServiceError.guestUnavailable
        }
        catch is ConfigurationError { throw ExecutionServiceError.invalidArgument }
        catch { throw unexpected(error, "an execution in VM \(vmID)") }
    }

    /// The request as the worker would get it: the image's process, the
    /// caller's input and the run's broker environment.
    private static func resolve(
        vm: VMSnapshot, run: RunSnapshot, input: AdditionalExecutionInput, store: StateStore,
        metadata: any ImageProcessMetadataProviding,
        brokerEnvironment: (@Sendable (String) async -> [String: String])?
    ) async throws -> WorkerExecutionSpec {
        let specSnapshot = try await store.currentSpec(vmID: vm.id)
        let spec = try ConfigurationParser.validateVMSpec(
            Data(specSnapshot.normalizedJSON.utf8)).spec
        let image = try await metadata.metadata(for: spec)
        do {
            return try ProcessResolver.additional(
                image: image.process, request: input, users: image.users, groups: image.groups,
                broker: await brokerEnvironment?(run.id) ?? [:])
        } catch let error as ProcessResolutionError {
            throw ExecutionServiceError.invalidRequest(
                ProcessResolver.explain(error, user: input.user ?? image.process.user))
        } catch { throw ExecutionServiceError.invalidArgument }
    }

    /// S04A2A: the receipt of an execution this key already accepted, read
    /// from the store alone (the same digest check), or nil if the key is new.
    /// A new key is never accepted here: the store refuses it without a
    /// ready guest channel.
    private func replayAccepted(
        vmID: String, input: AdditionalExecutionInput, idempotencyKey: String, now: Date
    ) async throws -> ExecutionReceipt? {
        let vm = try await store.vm(id: vmID)
        let run = try await store.run(id: input.runID)
        guard run.vmID == vm.id else { return nil }
        let resolved = try await Self.resolve(
            vm: vm, run: run, input: input, store: store, metadata: metadata,
            brokerEnvironment: brokerEnvironment)
        let accepted = try await store.beginExecution(ExecutionAcceptance(
            id: UUID().uuidString.lowercased(), vmID: vm.id, runID: run.id,
            operationID: UUID().uuidString.lowercased(), kind: .exec,
            canonicalRequest: try resolved.canonicalData(), requestDigest: try resolved.digest(),
            createdAt: Self.timestamp(now), deadlineAt: nil, readyGuestChannel: false,
            idempotencyScope: "execution:\(vm.id)", idempotencyKey: idempotencyKey))
        guard accepted.replayed else { return nil }
        let current = try await store.execution(id: accepted.execution.id)
        return ExecutionReceipt(
            operationId: accepted.operation.id, executionId: current.id,
            state: current.state.rawValue, replayed: true)
    }

    public func cancel(
        id: String, idempotencyKey: String?
    ) async throws -> ExecutionCancellationReceipt {
        do { return try await enforcer.cancel(executionID: id, idempotencyKey: idempotencyKey) }
        catch StateStoreError.notFound {
            // C32: `koala run --detach` prints the execution ID before the
            // job's VM has booted; cancelling then cancels the job.
            let receipt: ExecutionCancellationReceipt?
            do { receipt = try await cancelPendingJob?(id) }
            catch { throw unexpected(error, "cancelling the job of execution \(id)") }
            guard let receipt else { throw ExecutionServiceError.notFound }
            return receipt
        }
        catch StateStoreError.invalidState { throw ExecutionServiceError.invalidState }
        catch StateStoreError.idempotencyConflict {
            throw ExecutionServiceError.idempotencyConflict
        } catch { throw unexpected(error, "cancelling execution \(id)") }
    }

    public func get(id: String) async throws -> ExecutionView {
        do { return Self.view(try await store.execution(id: id)) }
        catch StateStoreError.notFound {
            // C33: a job's command that hasn't started, or never will.
            let stand: JobExecutionStand?
            do { stand = try await pendingJob?(id) }
            catch { throw unexpected(error, "reading the job of execution \(id)") }
            guard let stand else { throw ExecutionServiceError.notFound }
            return ExecutionView(
                executionId: id, vmId: stand.vmID, runId: stand.runID, operationId: stand.operationID,
                kind: "primary", state: stand.state, reason: stand.reason, exitCode: nil, signal: nil,
                deadlineAt: nil, startedAt: nil, finishedAt: stand.finishedAt, logsTruncated: false,
                vmStoppedForEnforcement: false)
        }
        catch { throw unexpected(error, "reading execution \(id)") }
    }

    /// C20: an error the API names only as `RESOURCE_EXHAUSTED`, reported
    /// first so the cause isn't lost.
    private func unexpected(_ error: Error, _ request: String) -> ExecutionServiceError {
        report("\(request) failed with RESOURCE_EXHAUSTED: \(String(reflecting: error))")
        return .resourceExhausted
    }

    public func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        let parts = request.path.split(separator: "/")
        guard request.method == "GET", parts.count == 4,
              parts[0] == "v1", parts[1] == "executions",
              parts[3] == "attach",
              request.query.keys.allSatisfy({ ["runId", "cursor", "write"].contains($0) }),
              request.query.keys.contains("runId"),
              request.query.keys.contains("write"),
              let writeText = request.query["write"],
              writeText == "true" || writeText == "false" else {
            return Self.attachFailure(
                status: 400, code: "INVALID_ARGUMENT",
                message: "The attach request is invalid.", request: request)
        }
        let executionID = String(parts[2])
        let runID = request.query["runId"]!
        let cursor: UInt64?
        if let raw = request.query["cursor"] {
            guard let parsed = UInt64(raw) else {
                return Self.attachFailure(
                    status: 400, code: "INVALID_ARGUMENT",
                    message: "The attach cursor is invalid.", request: request)
            }
            cursor = parsed
        } else {
            cursor = nil
        }
        do {
            let execution = try await store.execution(id: executionID)
            guard execution.runID == runID else {
                return Self.attachFailure(
                    status: 409, code: "STALE_RUN",
                    message: "The requested execution run is no longer current.",
                    request: request)
            }
            let session = try await lifecycle.withReadyWorker(
                vmID: execution.vmID, runID: runID
            ) { [streams] _, _, handle in
                try await streams.connect(
                    handle, executionID: executionID,
                    afterSequence: cursor, wantsWrite: writeText == "true")
            }
            return .accepted(session)
        } catch StateStoreError.notFound {
            return Self.attachFailure(
                status: 404, code: "NOT_FOUND",
                message: "The requested execution was not found.", request: request)
        } catch ManagerError.journal {
            // C49 (#452): as C46's exec refusal; reattaching can't help.
            return Self.attachFailure(
                status: 409, code: "STREAM_UNAVAILABLE",
                message: "The VM's run journal can't be read, so this execution can't be followed. "
                    + "Stop and start the VM; the execution then ends lost.",
                request: request, retryable: false)
        } catch {
            return Self.attachFailure(
                status: 409, code: "STREAM_UNAVAILABLE",
                message: "The execution stream cannot be attached.",
                request: request)
        }
    }

    private static func attachFailure(
        status: Int, code: String, message: String, request: APIRequest,
        retryable: Bool? = nil
    ) -> LocalWebSocketAttachResult {
        .rejected(.failure(
            status: status, code: code, message: message, retryable: retryable ?? (status == 409),
            requestID: request.requestID))
    }

    static func persist(
        _ status: WorkerExecutionStatus, store: StateStore,
        now: Date, keyed: Bool
    ) async throws -> ExecutionSnapshot {
        switch status.state {
        case .pending:
            return try await store.execution(id: status.executionId)
        case .running:
            guard let observed = status.observedAt else {
                throw ExecutionServiceError.guestUnavailable
            }
            return try await store.markExecutionRunning(
                id: status.executionId, requestDigest: status.requestDigest,
                observedAt: observed)
        case .completed, .failed:
            guard let reason = status.reason.flatMap({ ExecutionReason(rawValue: $0.rawValue) }),
                  let observed = status.observedAt else {
                throw ExecutionServiceError.guestUnavailable
            }
            let expiry = keyed ? Self.timestamp(now.addingTimeInterval(86_400)) : nil
            let finished = try await store.finishExecution(
                id: status.executionId, requestDigest: status.requestDigest,
                evidence: ExecutionResultEvidence(
                    reason: reason, exitCode: status.exitCode,
                    signal: status.signal, observedAt: observed,
                    idempotencyExpiresAt: expiry))
            FaultPoints.hit("exec.finished")
            return finished
        }
    }

    private static func view(_ value: ExecutionSnapshot) -> ExecutionView {
        ExecutionView(
            executionId: value.id, vmId: value.vmID, runId: value.runID,
            operationId: value.operationID, kind: value.kind.rawValue,
            state: value.state.rawValue, reason: value.reason?.rawValue,
            exitCode: value.exitCode, signal: value.signal,
            deadlineAt: value.deadlineAt, startedAt: value.startedAt,
            finishedAt: value.finishedAt, logsTruncated: value.logsTruncated,
            vmStoppedForEnforcement: value.vmStoppedForEnforcement)
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

public actor PrimaryExecutionCoordinator: PrimaryExecutionLaunching {
    private let store: StateStore
    private let metadata: any ImageProcessMetadataProviding
    private let worker: any WorkerExecutionCommunicating
    private let brokerEnvironment: (@Sendable (String) async -> [String: String])?
    private let dispatches: ExecutionDispatches

    public init(
        store: StateStore, metadata: any ImageProcessMetadataProviding,
        worker: any WorkerExecutionCommunicating = UnixWorkerExecutionClient(),
        brokerEnvironment: (@Sendable (String) async -> [String: String])? = nil,
        dispatches: ExecutionDispatches = .shared
    ) {
        self.store = store; self.metadata = metadata; self.worker = worker
        self.brokerEnvironment = brokerEnvironment; self.dispatches = dispatches
    }

    /// W10B: why a run's primary did not start, kept until the manager exits.
    private var startFailureReasons: [String: String] = [:]

    public func startFailureReason(runID: String) async -> String? { startFailureReasons[runID] }

    private func note(_ status: WorkerExecutionStatus, runID: String) {
        guard status.state == .failed, status.reason == .startFailed else { return }
        startFailureReasons[runID] = GuestStartFailure.explain(errno: status.startErrno)
    }

    public func startPrimary(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        handle: ManagedWorkerHandle
    ) async throws -> PrimaryExecutionOutcome {
        let identity = try await primaryIdentity(runID: run.id)
        if let execution = try await store.primaryExecution(runID: run.id) {
            try Self.require(execution, matches: identity)
            return try await queryPrimary(vm: vm, run: run, handle: handle)
        }
        let resolved: WorkerExecutionSpec
        let deadlineAt: String?
        var selector: String?
        do {
            let parsed = try ConfigurationParser.validateVMSpec(
                Data(spec.normalizedJSON.utf8)).spec
            let image = try await metadata.metadata(for: parsed)
            selector = parsed.process.user ?? image.process.user
            resolved = try ProcessResolver.primary(
                image: image.process, overrides: parsed.process, users: image.users, groups: image.groups,
                broker: await brokerEnvironment?(run.id) ?? [:])
            switch parsed.process.timeout {
            case .omitted, .unlimited:
                deadlineAt = nil
            case .seconds(let seconds):
                deadlineAt = ExecutionService.timestamp(
                    Date().addingTimeInterval(TimeInterval(seconds)))
            }
        } catch let error as ProcessResolutionError {
            startFailureReasons[run.id] = ProcessResolver.explain(error, user: selector)
            return .definitelyNotStarted
        } catch {
            startFailureReasons[run.id] = "the VM's process could not be resolved from its image and spec"
            return .definitelyNotStarted
        }
        let digest = try resolved.digest()
        dispatches.begin(identity.executionID)
        defer { dispatches.end(identity.executionID) }
        let accepted = try await store.beginExecution(ExecutionAcceptance(
            id: identity.executionID, vmID: vm.id, runID: run.id,
            operationID: identity.operationID, kind: .primary,
            canonicalRequest: try resolved.canonicalData(), requestDigest: digest,
            createdAt: ExecutionService.timestamp(Date()), deadlineAt: deadlineAt,
            readyGuestChannel: true))
        let status: WorkerExecutionStatus
        do {
            status = accepted.replayed
                ? try await worker.query(
                    handle, executionID: identity.executionID, kind: .primary,
                    requestDigest: digest)
                : try await worker.start(
                    handle, executionID: identity.executionID,
                    kind: .primary, spec: resolved)
        } catch { return .uncertain }
        note(status, runID: run.id)
        _ = try await ExecutionService.persist(
            status, store: store, now: Date(), keyed: false)
        return Self.outcome(status)
    }

    public func queryPrimary(
        vm: VMSnapshot, run: RunSnapshot, handle: ManagedWorkerHandle
    ) async throws -> PrimaryExecutionOutcome {
        let identity = try await primaryIdentity(runID: run.id)
        guard let execution = try await store.primaryExecution(runID: run.id) else {
            return .definitelyNotStarted
        }
        try Self.require(execution, matches: identity)
        if execution.state == .completed { return .terminal }
        if execution.state == .failed {
            guard execution.reason == .startFailed else { return .terminal }
            // W10B: the worker's journal can record the failure before a
            // poll sees it; the errno is only on the worker's live status.
            if startFailureReasons[run.id] == nil {
                if let intent = try? await store.executionIntent(id: execution.id),
                   let status = try? await worker.query(
                    handle, executionID: execution.id, kind: .primary,
                    requestDigest: intent.requestDigest) {
                    note(status, runID: run.id)
                }
                if startFailureReasons[run.id] == nil {
                    startFailureReasons[run.id] = GuestStartFailure.explain(errno: nil)
                }
            }
            return .definitelyNotStarted
        }
        let intent = try await store.executionIntent(id: execution.id)
        let status: WorkerExecutionStatus
        do {
            if execution.state == .pending, let spec = Self.accepted(intent) {
                // C14: accepted, but perhaps never sent (the manager stopped
                // in between). The job is still waiting for it, so it is sent
                // again: a worker that has it answers as a query, and one
                // that doesn't starts it once.
                dispatches.begin(execution.id)
                defer { dispatches.end(execution.id) }
                status = try await worker.start(
                    handle, executionID: execution.id, kind: .primary, spec: spec)
            } else {
                status = try await worker.query(
                    handle, executionID: execution.id, kind: .primary,
                    requestDigest: intent.requestDigest)
            }
        } catch { return .uncertain }
        note(status, runID: run.id)
        _ = try await ExecutionService.persist(
            status, store: store, now: Date(), keyed: false)
        return Self.outcome(status)
    }

    /// The accepted request, if it decodes to exactly what was accepted.
    private static func accepted(_ intent: ExecutionIntentSnapshot) -> WorkerExecutionSpec? {
        guard let spec = try? JSONDecoder().decode(
                WorkerExecutionSpec.self, from: Data(intent.canonicalRequestJSON.utf8)),
              (try? spec.digest()) == intent.requestDigest else { return nil }
        return spec
    }

    private static func outcome(_ status: WorkerExecutionStatus) -> PrimaryExecutionOutcome {
        switch status.state {
        case .pending: .uncertain
        case .running: .running
        case .completed: .terminal
        case .failed: status.reason == .startFailed ? .definitelyNotStarted : .terminal
        }
    }

    private func primaryIdentity(runID: String) async throws
        -> (executionID: String, operationID: String) {
        if let job = try await store.jobIntent(runID: runID) {
            return (job.identity.executionID, job.identity.executionOperationID)
        }
        return (
            Self.stableUUID("primary-execution:\(runID)"),
            Self.stableUUID("primary-operation:\(runID)"))
    }

    private static func require(
        _ execution: ExecutionSnapshot,
        matches identity: (executionID: String, operationID: String)
    ) throws {
        guard execution.id == identity.executionID,
              execution.operationID == identity.operationID else {
            throw StateStoreError.invalidState(
                "primary execution conflicts with accepted job identity")
        }
    }

    private static func stableUUID(_ input: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }
}
