import Foundation
import KoalaCore
import KoalaResources
import KoalaWorker

public actor LifecycleManager {
    private let store: StateStore
    private let admission: ResourceAdmissionController
    private let runtime: any WorkerRuntimeManaging
    private let control: any WorkerControlCommunicating
    private let journal: any WorkerJournalReading
    private let configuration: ManagerConfiguration
    private var busyVMs: Set<String> = []

    public init(
        store: StateStore, admission: ResourceAdmissionController,
        runtime: any WorkerRuntimeManaging,
        control: any WorkerControlCommunicating = UnixWorkerControlClient(),
        journal: any WorkerJournalReading = StrictWorkerJournalReader(),
        configuration: ManagerConfiguration = ManagerConfiguration()
    ) {
        self.store = store; self.admission = admission; self.runtime = runtime
        self.control = control; self.journal = journal; self.configuration = configuration
    }

    public func start(_ request: ManagerStartRequest) async throws -> VMSnapshot {
        try enter(request.run.vmID)
        defer { leave(request.run.vmID) }
        guard request.run.ownerPID == nil, request.run.ownerStartIdentity == nil else {
            throw ManagerError.invalidIdentity("process observation must be bound after launch")
        }
        try Task.checkCancellation()
        _ = try await admission.admitRun(
            request.run, expectedFilesystemDevice: request.expectedFilesystemDevice)
        let run = try await store.run(id: request.run.id)
        let vm = try await store.vm(id: request.run.vmID)
        let spec = try await store.currentSpec(vmID: request.run.vmID)
        let handle: ManagedWorkerHandle
        do {
            handle = try await runtime.launch(
                WorkerLaunchRequest(vm: vm, run: run, spec: spec))
        } catch is CancellationError {
            try await cancelAdmittedStart(run: run, knownHandle: nil)
            throw CancellationError()
        } catch let failure as WorkerLaunchFailure {
            switch failure {
            case .definitelyNotStarted:
                return try await confirm(
                    run: run, operationID: request.run.operationID,
                    evidence: Self.evidence(source: "launch"),
                    disposition: .failed, failureCode: "WORKER_NOT_STARTED")
            case .outcomeUnknown(let reason):
                return try await makeUnknown(
                    run: run, operationID: request.run.operationID,
                    code: "LAUNCH_OUTCOME_UNKNOWN", detail: reason)
            }
        } catch {
            return try await makeUnknown(
                run: run, operationID: request.run.operationID,
                code: "LAUNCH_OUTCOME_UNKNOWN", detail: String(describing: error))
        }
        do {
            try validate(handle: handle, run: run, requireProcessMatch: false)
            _ = try await store.bindRunProcessIdentity(
                runID: run.id, ownerInstanceID: run.ownerInstanceID,
                pid: handle.pid, startIdentity: handle.processStartIdentity)
            for attempt in 0..<configuration.readinessAttempts {
                try Task.checkCancellation()
                let response = try await control.status(handle)
                try await ingest(handle: handle, response: response)
                switch response.phase {
                case .ready:
                    return try await store.markRunReady(
                        runID: run.id, ownerInstanceID: run.ownerInstanceID,
                        completedAt: Self.timestamp())
                case .stopped:
                    return try await confirm(
                        run: run, operationID: request.run.operationID,
                        evidence: Self.evidence(source: "worker-control", response: response),
                        disposition: .failed, failureCode: "BOOT_FAILED")
                case .degraded:
                    return try await makeUnknown(
                        run: run, operationID: request.run.operationID,
                        code: "BOOT_TERMINATION_UNCERTAIN")
                case .starting:
                    if attempt + 1 < configuration.readinessAttempts {
                        try await Task.sleep(
                            nanoseconds: configuration.readinessPollNanoseconds)
                    }
                case .stopping:
                    return try await makeUnknown(
                        run: run, operationID: request.run.operationID,
                        code: "BOOT_STOPPING")
                }
            }
            return try await makeUnknown(
                run: run, operationID: request.run.operationID, code: "BOOT_TIMEOUT")
        } catch is CancellationError {
            try await cancelAdmittedStart(run: run, knownHandle: handle)
            throw CancellationError()
        } catch {
            return try await makeUnknown(
                run: run, operationID: request.run.operationID,
                code: "WORKER_CONTROL_UNKNOWN", detail: String(describing: error))
        }
    }

    public func stop(_ request: ManagerStopRequest) async throws -> VMSnapshot {
        try enter(request.vmID)
        defer { leave(request.vmID) }
        return try await stopLocked(request)
    }

    public func recover() async -> [RecoveryResult] {
        let inventory: [RecoveryRunSnapshot]
        do { inventory = try await store.recoveryInventory() }
        catch {
            return [RecoveryResult(
                vmID: "", runID: "", state: .terminationUnknown,
                error: String(describing: error))]
        }
        var results: [RecoveryResult] = []
        for item in inventory {
            do {
                try enter(item.vm.id)
                defer { leave(item.vm.id) }
                let vm = try await reconcile(item)
                results.append(RecoveryResult(
                    vmID: vm.id, runID: item.run.id,
                    state: vm.observedState, error: nil))
            } catch {
                let state = (try? await store.vm(id: item.vm.id).observedState)
                    ?? .terminationUnknown
                results.append(RecoveryResult(
                    vmID: item.vm.id, runID: item.run.id, state: state,
                    error: String(describing: error)))
            }
        }
        return results
    }

    private func stopLocked(_ request: ManagerStopRequest) async throws -> VMSnapshot {
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: request.operationID, vmID: request.vmID, runID: request.runID,
            kind: request.kind, createdAt: Self.timestamp()))
        guard let item = try await store.recoveryInventory().first(where: {
            $0.run.id == request.runID && $0.vm.id == request.vmID
        }) else { throw ManagerError.invalidIdentity("run is not recoverable") }
        return try await resolveStop(item: item, operationID: request.operationID)
    }

    private func resolveStop(
        item: RecoveryRunSnapshot, operationID: String,
        knownHandle: ManagedWorkerHandle? = nil
    ) async throws -> VMSnapshot {
        let lookup: WorkerLookupResult
        if let knownHandle { lookup = .found(knownHandle) }
        else { lookup = await runtime.locate(item) }
        switch lookup {
        case .found(let handle):
            let response: WorkerControlResponse
            do {
                try validate(handle: handle, run: item.run, requireProcessMatch: true)
                response = try await control.stop(handle)
                try await ingest(handle: handle, response: response)
            } catch {
                return try await makeUnknown(
                    run: item.run, operationID: operationID,
                    code: "STOP_CONTROL_UNKNOWN", detail: String(describing: error))
            }
            guard response.phase == .stopped else {
                return try await makeUnknown(
                    run: item.run, operationID: operationID,
                    code: "STOP_NOT_CONFIRMED")
            }
            return try await confirm(
                run: item.run, operationID: operationID,
                evidence: Self.evidence(source: "worker-control", response: response),
                disposition: .stopped, failureCode: nil)
        case .confirmedAbsent(let evidence):
            return try await confirm(
                run: item.run, operationID: operationID, evidence: evidence,
                disposition: .stopped, failureCode: nil)
        case .uncertain(let reason):
            return try await makeUnknown(
                run: item.run, operationID: operationID,
                code: "WORKER_IDENTITY_UNCERTAIN", detail: reason)
        }
    }

    private func cancelAdmittedStart(
        run: RunSnapshot, knownHandle: ManagedWorkerHandle?
    ) async throws {
        let now = Self.timestamp()
        try await store.advanceOperation(
            id: try startOperationID(runID: run.id), state: .cancelled,
            checkpoint: "start-cancelled", completedAt: now)
        let cancelID = "cancel-\(UUID().uuidString.lowercased())"
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: cancelID, vmID: run.vmID, runID: run.id,
            kind: "cancel-start", createdAt: now))
        guard let item = try await store.recoveryInventory().first(where: {
            $0.run.id == run.id
        }) else { throw ManagerError.invalidIdentity("cancelled run disappeared") }
        _ = try await resolveStop(
            item: item, operationID: cancelID, knownHandle: knownHandle)
    }

    private func reconcile(_ item: RecoveryRunSnapshot) async throws -> VMSnapshot {
        switch await runtime.locate(item) {
        case .found(let handle):
            do {
                try validate(handle: handle, run: item.run, requireProcessMatch: true)
                let response = try await control.status(handle)
                try await ingest(handle: handle, response: response)
                return try await apply(response: response, to: item)
            } catch {
                return try await reconcileUncertain(
                    item, detail: String(describing: error))
            }
        case .confirmedAbsent(let evidence):
            let operation = try await reconciliationOperation(for: item)
            let stopped = item.vm.observedState == .stopping
            return try await confirm(
                run: item.run, operationID: operation.id, evidence: evidence,
                disposition: stopped ? .stopped : .failed,
                failureCode: stopped ? nil : "WORKER_LOST")
        case .uncertain(let reason):
            return try await reconcileUncertain(item, detail: reason)
        }
    }

    private func apply(
        response: WorkerControlResponse, to item: RecoveryRunSnapshot
    ) async throws -> VMSnapshot {
        switch (item.vm.observedState, response.phase) {
        case (.starting, .ready):
            return try await store.markRunReady(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID,
                completedAt: Self.timestamp())
        case (.running, .ready), (.degraded, .degraded), (.starting, .starting),
             (.stopping, .stopping):
            return try await store.vm(id: item.vm.id)
        case (.running, .degraded):
            return try await store.markRunDegraded(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID)
        case (.degraded, .ready):
            return try await store.markRunRecovered(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID)
        case (.terminationUnknown, .ready), (.terminationUnknown, .degraded):
            let operation = try await reconciliationOperation(for: item)
            return try await store.markRunReattached(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID,
                operationID: operation.id,
                observedState: response.phase == .ready ? .running : .degraded,
                completedAt: Self.timestamp())
        case (_, .stopped):
            let operation = try await reconciliationOperation(for: item)
            let stopped = item.vm.observedState == .stopping
            return try await confirm(
                run: item.run, operationID: operation.id,
                evidence: Self.evidence(source: "recovery-control", response: response),
                disposition: stopped ? .stopped : .failed,
                failureCode: stopped ? nil : "WORKER_STOPPED_UNEXPECTEDLY")
        default:
            return try await reconcileUncertain(
                item, detail: "incompatible observed phases")
        }
    }

    private func reconcileUncertain(
        _ item: RecoveryRunSnapshot, detail: String
    ) async throws -> VMSnapshot {
        if item.vm.observedState == .terminationUnknown {
            return try await store.vm(id: item.vm.id)
        }
        let operation = try await reconciliationOperation(for: item)
        return try await makeUnknown(
            run: item.run, operationID: operation.id,
            code: "RECOVERY_UNCERTAIN", detail: detail)
    }

    private func reconciliationOperation(
        for item: RecoveryRunSnapshot
    ) async throws -> OperationSnapshot {
        if let active = item.activeOperation { return active }
        return try await store.beginReconciliation(LifecycleOperationRequest(
            id: "reconcile-\(UUID().uuidString.lowercased())",
            vmID: item.vm.id, runID: item.run.id, kind: "reconcile",
            createdAt: Self.timestamp()))
    }

    private func startOperationID(runID: String) async throws -> String {
        guard let operation = try await store.recoveryInventory()
            .first(where: { $0.run.id == runID })?.activeOperation,
              operation.kind == "start" else {
            throw ManagerError.invalidIdentity("running start operation missing")
        }
        return operation.id
    }

    private func ingest(
        handle: ManagedWorkerHandle, response: WorkerControlResponse
    ) async throws {
        let run = try await store.run(id: handle.runID)
        guard response.lastJournalSequence <= UInt64(Int64.max) else {
            throw ManagerError.journal("worker high-water overflow")
        }
        let records = try journal.events(
            from: handle, after: run.lastIngestedSequence,
            through: Int64(response.lastJournalSequence))
        let highWater = try await store.ingestWorkerEvents(
            runID: handle.runID, events: records)
        guard highWater == Int64(response.lastJournalSequence) else {
            throw ManagerError.journal("journal does not reach authenticated high-water")
        }
    }

    private func validate(
        handle: ManagedWorkerHandle, run: RunSnapshot, requireProcessMatch: Bool
    ) throws {
        guard handle.runID == run.id,
              handle.workerInstanceID == run.ownerInstanceID,
              handle.pid > 0, !handle.processStartIdentity.isEmpty,
              (32...128).contains(handle.reconnectSecret.count) else {
            throw ManagerError.invalidIdentity("run, worker or secret")
        }
        if requireProcessMatch {
            guard run.ownerPID == handle.pid,
                  run.ownerStartIdentity == handle.processStartIdentity else {
                throw ManagerError.invalidIdentity("process observation mismatch")
            }
        }
    }

    private func confirm(
        run: RunSnapshot, operationID: String, evidence: Data,
        disposition: TerminationDisposition, failureCode: String?
    ) async throws -> VMSnapshot {
        try await store.confirmLifecycleTermination(
            runID: run.id, ownerInstanceID: run.ownerInstanceID,
            at: Self.timestamp(), evidence: evidence, operationID: operationID,
            disposition: disposition, failureCode: failureCode)
    }

    private func makeUnknown(
        run: RunSnapshot, operationID: String, code: String, detail: String? = nil
    ) async throws -> VMSnapshot {
        _ = detail
        return try await store.recordTerminationUnknown(
            runID: run.id, ownerInstanceID: run.ownerInstanceID,
            operationID: operationID, errorCode: code, recordedAt: Self.timestamp())
    }

    private func enter(_ vmID: String) throws {
        guard busyVMs.insert(vmID).inserted else {
            throw ManagerError.operationInProgress(vmID)
        }
    }

    private func leave(_ vmID: String) { busyVMs.remove(vmID) }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func evidence(
        source: String, response: WorkerControlResponse? = nil,
        detail: String? = nil
    ) -> Data {
        var value: [String: Any] = ["source": source]
        if let response {
            value["runId"] = response.runId
            value["workerInstanceId"] = response.workerInstanceId
            value["phase"] = response.phase.rawValue
            value["journalHighWater"] = response.lastJournalSequence
        }
        if let detail { value["detail"] = detail }
        return (try? JSONSerialization.data(
            withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{\"source\":\"manager\"}".utf8)
    }
}

public final class LifecyclePressureResponder: PressureResponding, @unchecked Sendable {
    private let lock = NSLock()
    private var manager: LifecycleManager?

    public init() {}

    public func install(_ manager: LifecycleManager) {
        lock.withLock { self.manager = manager }
    }

    public func requestStop(
        run: LiveRunReservation, reason: PressureReason, deadline: Date
    ) async -> PressureStopResult {
        guard Date() < deadline, let manager = lock.withLock({ manager }) else {
            return .terminationUncertain
        }
        do {
            let vm = try await manager.stop(ManagerStopRequest(
                vmID: run.vmID, runID: run.runID,
                operationID: "pressure-\(UUID().uuidString.lowercased())",
                kind: "pressure-stop"))
            guard Date() <= deadline else { return .terminationUncertain }
            return [.stopped, .failed, .deleting, .deleted].contains(vm.observedState)
                ? .confirmed : .terminationUncertain
        } catch { return .terminationUncertain }
    }
}
