import Crypto
import Foundation
import KoalaCore
import KoalaManager
import KoalaWorker

public protocol ExecutionTimeSource: Sendable {
    func now() async -> Date
    func sleep(until deadline: Date) async throws
}

public struct SystemExecutionTimeSource: ExecutionTimeSource {
    public init() {}
    public func now() async -> Date { Date() }
    public func sleep(until deadline: Date) async throws {
        let duration = max(0, deadline.timeIntervalSince(Date()))
        try await ContinuousClock().sleep(for: .seconds(duration))
    }
}

public struct ExecutionCancellationReceipt: Codable, Equatable, Sendable {
    public let operationId: String
    public let executionId: String
    public let reason: String
    public let state: String
    public let replayed: Bool

    public init(operationId: String, executionId: String, reason: String, state: String, replayed: Bool) {
        self.operationId = operationId; self.executionId = executionId
        self.reason = reason; self.state = state; self.replayed = replayed
    }
}

public actor ExecutionEnforcer {
    private let store: StateStore
    private let lifecycle: LifecycleManager
    private let worker: any WorkerExecutionCommunicating
    private let time: any ExecutionTimeSource
    private let dispatches: ExecutionDispatches
    private var timers: [String: Task<Void, Never>] = [:]
    private var active: Set<String> = []

    public init(
        store: StateStore, lifecycle: LifecycleManager,
        worker: any WorkerExecutionCommunicating = UnixWorkerExecutionClient(),
        time: any ExecutionTimeSource = SystemExecutionTimeSource(),
        dispatches: ExecutionDispatches = .shared
    ) {
        self.store = store; self.lifecycle = lifecycle
        self.worker = worker; self.time = time; self.dispatches = dispatches
    }

    public func start() async throws { try await rescan() }

    public func notifyResumeOrWallClockChange() async throws { try await rescan() }

    public func rescan() async throws {
        let executions = try await store.nonterminalExecutionsWithDeadlines()
        let deadlineIDs = Set(executions.map(\.id))
        for id in Array(timers.keys) where !deadlineIDs.contains(id) {
            timers.removeValue(forKey: id)?.cancel()
        }
        let now = await time.now()
        for execution in executions {
            guard let raw = execution.deadlineAt, let deadline = Self.parse(raw) else {
                throw ExecutionServiceError.resourceExhausted
            }
            if deadline <= now {
                _ = try await acceptTimeout(execution: execution, now: now)
            } else if timers[execution.id] == nil {
                let source = time
                timers[execution.id] = Task { [weak self] in
                    do { try await source.sleep(until: deadline) }
                    catch { return }
                    await self?.deadlineReached(executionID: execution.id)
                }
            }
        }
        for enforcement in try await store.pendingExecutionEnforcements() {
            scheduleEnforcement(enforcement.executionID)
        }
    }

    public func cancel(
        executionID: String, idempotencyKey: String?,
        operationID: String = UUID().uuidString.lowercased()
    ) async throws -> ExecutionCancellationReceipt {
        let now = await time.now()
        let digest = Self.digest("execution-cancel:\(executionID)")
        let accepted = try await store.beginExecutionEnforcement(
            ExecutionEnforcementAcceptance(
                executionID: executionID, operationID: operationID,
                reason: .cancelled, requestedAt: Self.timestamp(now),
                idempotencyScope: idempotencyKey.map { _ in "execution-cancel:\(executionID)" },
                idempotencyKey: idempotencyKey,
                requestDigest: idempotencyKey.map { _ in digest }))
        scheduleEnforcement(executionID)
        return ExecutionCancellationReceipt(
            operationId: accepted.operation.id, executionId: executionID,
            reason: accepted.enforcement.reason.rawValue,
            state: accepted.operation.state.rawValue, replayed: accepted.replayed)
    }

    private func deadlineReached(executionID: String) async {
        timers.removeValue(forKey: executionID)
        guard let execution = try? await store.execution(id: executionID),
              [.pending, .running].contains(execution.state) else { return }
        do { _ = try await acceptTimeout(execution: execution, now: await time.now()) }
        catch { return }
    }

    @discardableResult
    private func acceptTimeout(
        execution: ExecutionSnapshot, now: Date
    ) async throws -> ExecutionEnforcementAcceptanceResult {
        let operationID = Self.stableUUID("execution-timeout:\(execution.id)")
        let accepted = try await store.beginExecutionEnforcement(
            ExecutionEnforcementAcceptance(
                executionID: execution.id, operationID: operationID,
                reason: .timedOut, requestedAt: Self.timestamp(now)))
        scheduleEnforcement(execution.id)
        return accepted
    }

    private func scheduleEnforcement(_ executionID: String) {
        timers.removeValue(forKey: executionID)?.cancel()
        guard active.insert(executionID).inserted else { return }
        Task { [weak self] in await self?.perform(executionID: executionID) }
    }

    private func perform(executionID: String) async {
        defer { active.remove(executionID) }
        // C14: a cancel sent while the start is still on its way could reach
        // the worker first and fence it; wait for the start's answer.
        if dispatches.contains(executionID) {
            scheduleRetry(executionID)
            return
        }
        do {
            let execution = try await store.execution(id: executionID)
            let intent = try await store.executionIntent(id: executionID)
            let enforcement = try await store.executionEnforcement(executionID: executionID)
            guard let enforcement, enforcement.checkpoint != .completed else { return }
            var observedExit: Int32?
            var observedSignal: Int32?
            var terminalObserved = false
            if [.accepted, .termSent].contains(enforcement.checkpoint) {
                do {
                    if enforcement.checkpoint == .accepted {
                        _ = try await store.advanceExecutionEnforcement(
                            executionID: executionID, checkpoint: .termSent)
                    }
                    let status = try await lifecycle.withReadyWorker(
                        vmID: execution.vmID, runID: execution.runID
                    ) { [worker] _, _, handle in
                        try await worker.cancel(
                            handle, executionID: executionID,
                            kind: execution.kind == .primary ? .primary : .exec,
                            requestDigest: intent.requestDigest)
                    }
                    terminalObserved = [.completed, .failed].contains(status.state)
                    observedExit = status.exitCode; observedSignal = status.signal
                    if !terminalObserved {
                        _ = try await store.advanceExecutionEnforcement(
                            executionID: executionID, checkpoint: .killSent)
                    }
                } catch ManagerError.operationInProgress {
                    scheduleRetry(executionID)
                    return
                } catch {
                    terminalObserved = false
                }
            }
            var vmStopped = false
            if !terminalObserved {
                _ = try? await store.advanceExecutionEnforcement(
                    executionID: executionID, checkpoint: .vmStopping)
                let stopID = Self.stableUUID("execution-enforcement-stop:\(executionID)")
                do {
                    _ = try await lifecycle.stop(ManagerStopRequest(
                        vmID: execution.vmID, runID: execution.runID,
                        operationID: stopID, kind: "execution-enforcement"))
                } catch ManagerError.operationInProgress {
                    scheduleRetry(executionID)
                    return
                } catch {
                    // Termination evidence below remains authoritative.
                }
                vmStopped = (try await store.run(id: execution.runID)).terminationConfirmedAt != nil
                guard vmStopped else { return }
            }
            let now = await time.now()
            _ = try await store.completeExecutionEnforcement(
                executionID: executionID, requestDigest: intent.requestDigest,
                observedAt: Self.timestamp(now), observedExitCode: observedExit,
                observedSignal: observedSignal, vmStopped: vmStopped,
                idempotencyExpiresAt: Self.timestamp(now.addingTimeInterval(86_400)))
        } catch {
            // Durable enforcement remains resumable by the next scan.
        }
    }

    private func scheduleRetry(_ executionID: String) {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            await self?.scheduleEnforcement(executionID)
        }
    }

    private static func parse(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: value)
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func stableUUID(_ value: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }
}
