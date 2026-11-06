import KoalaSystem
import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore
import KoalaManager
import KoalaResources

// W07B2: `POST /v1/vms/{id}/start` and `/stop` for environment and service
// VMs. Each request is a keyed `vm.start`/`vm.stop` operation; the lifecycle
// manager does the work under its own inner start/stop operation.

public actor VMLifecycleService {
    private let state: StateStore
    private let operations: OperationService
    private let lifecycle: LifecycleManager
    private let budget: ResourceBudget
    private let expectedFilesystemDevice: UInt64
    private let diagnostics: (@Sendable (String) -> Void)?

    /// `storageRoot` is the disk storage root; runs are admitted against its
    /// filesystem.
    public init(
        state: StateStore, operations: OperationService, lifecycle: LifecycleManager,
        budget: ResourceBudget, storageRoot: URL,
        diagnostics: (@Sendable (String) -> Void)? = nil
    ) throws {
        var status = stat()
        guard lstat(storageRoot.standardizedFileURL.path, &status) == 0 else {
            throw StateStoreError.invalidInput("storage root")
        }
        self.state = state; self.operations = operations; self.lifecycle = lifecycle
        self.budget = budget; self.expectedFilesystemDevice = UInt64(status.st_dev)
        self.diagnostics = diagnostics
    }

    // MARK: Start

    public func start(id: String, request: APIRequest) async throws -> OperationReceipt {
        // A keyed replay returns the original outcome before any state check.
        let receipt = try await operations.accept(
            kind: "vm.start", scope: "POST /v1/vms/\(id)/start", request: request,
            resourceID: id, vmID: id)
        if receipt.replayed { return receipt }
        do {
            let vm = try await liveVM(id)
            try await checkPrecondition(id: id, request: request)
            if let run = try await currentRun(id) {
                // Starting a running VM returns its current run.
                guard vm.observedState == .running else {
                    throw StateStoreError.invalidState("vm \(id) is \(vm.observedState.rawValue)")
                }
                return try await satisfied(receipt, result: ["vmId": id, "runId": run.id, "state": "Running"])
            }
            guard [.stopped, .failed].contains(vm.observedState) else {
                throw StateStoreError.invalidState("vm \(id) is \(vm.observedState.rawValue)")
            }
            let operationID = receipt.operationId
            Task { await self.runStart(operationID: operationID, vm: vm) }
            return receipt
        } catch {
            try? await operations.complete(
                id: receipt.operationId, state: .failed, checkpoint: "vm-start-refused",
                errorCode: Self.code(error))
            throw error
        }
    }

    func runStart(operationID: String, vm: VMSnapshot) async {
        let runID = UUID().uuidString.lowercased()
        let innerID = UUID().uuidString.lowercased()
        do {
            try await state.advanceOperation(id: operationID, state: .running, checkpoint: "vm-starting")
            let spec = try await state.currentSpec(vmID: vm.id)
            let parsed = try ConfigurationParser.validateVMSpec(Data(spec.normalizedJSON.utf8)).spec
            guard let resources = parsed.resources,
                  let writable = try await state.writableDisks(vmID: vm.id).first else {
                throw StateStoreError.invalidState("vm \(vm.id) has no storage")
            }
            let volumes = try await state.disks(includeDeleted: false).filter { disk in
                disk.kind == .volume && disk.attachments.contains { $0.vmID == vm.id }
            }
            let profile: ResourceProfile = spec.profileID.hasPrefix("full") ? .full : .lean
            let request = RunCreation(
                id: runID, vmID: vm.id, operationID: innerID,
                ownerInstanceID: UUID().uuidString.lowercased(),
                createdAt: Self.timestamp(Date()),
                leases: [RunLease(id: "run-disk-\(runID)", diskID: writable.id)]
                    + volumes.map { RunLease(id: "run-volume-\(runID)-\($0.id)", diskID: $0.id) },
                reservations: [
                    RunReservation(id: "run-memory-\(runID)", kind: .guestMemory,
                                   bytes: Int64(resources.memoryMiB) << 20),
                    RunReservation(id: "run-overhead-\(runID)", kind: .hostOverhead,
                                   bytes: budget.overhead(for: profile)),
                    RunReservation(id: "run-growth-\(runID)", kind: .diskGrowth,
                                   bytes: budget.growth(for: vm.mode)),
                ])
            let started = try await lifecycle.start(ManagerStartRequest(
                run: request, expectedFilesystemDevice: expectedFilesystemDevice))
            if started.observedState == .running {
                try await operations.complete(
                    id: operationID, state: .succeeded, checkpoint: "vm-running",
                    resultJSON: try Self.result(["vmId": vm.id, "runId": runID, "state": "Running"]))
            } else {
                let inner = try? await state.operation(id: innerID)
                // W10B: the lifecycle's reason (`{"reason": ...}`) goes to the user's operation.
                try await operations.complete(
                    id: operationID, state: .failed, checkpoint: "vm-start-failed",
                    resultJSON: inner?.resultJSON.map { Data($0.utf8) },
                    errorCode: inner?.errorCode ?? "VM_START_FAILED")
            }
        } catch {
            diagnostics?("vm.start \(operationID) failed: \(error)")
            try? await operations.complete(
                id: operationID, state: .failed, checkpoint: "vm-start-failed",
                resultJSON: Self.admissionReason(error).flatMap { try? Self.result(["reason": $0]) },
                errorCode: Self.code(error))
        }
    }

    /// W18: why admission refused a start, in figures the user can compare
    /// with `koala system info`; C32: or which grant a start needs; nil for
    /// any other failure.
    static func admissionReason(_ error: Error) -> String? {
        switch error {
        case StateStoreError.insufficientMemory(let requested, let available):
            return "not enough memory for new VMs: this VM needs \(size(requested)) (its memory plus host "
                + "overhead) and \(size(available)) is free for new VMs; see koala system info"
        case StateStoreError.insufficientDisk(let requested, let available):
            return "not enough disk space for new VMs: this VM needs \(size(requested)) to grow into and "
                + "\(size(available)) is free for new VMs; see koala system info"
        case ResourceAdmissionError.pressure(_, let cause):
            return "\(cause); see koala system info"
        // C32: a share or secret that needs approval says which and why.
        case ManagerError.grantRequired(let detail):
            return ShareGrantError.reason(of: detail)
        default:
            return nil
        }
    }

    /// MiB below 1 GiB, else GiB with one decimal.
    static func size(_ bytes: Int64) -> String {
        bytes < 1 << 30 ? "\(bytes >> 20) MiB" : String(format: "%.1f GiB", Double(bytes) / Double(1 << 30))
    }

    // MARK: Stop

    public func stop(id: String, request: APIRequest) async throws -> OperationReceipt {
        let receipt = try await operations.accept(
            kind: "vm.stop", scope: "POST /v1/vms/\(id)/stop", request: request,
            resourceID: id, vmID: id)
        if receipt.replayed { return receipt }
        do {
            let vm = try await liveVM(id)
            try await checkPrecondition(id: id, request: request)
            guard let run = try await currentRun(id) else {
                // Stopping a stopped VM succeeds without effect.
                guard [.stopped, .failed].contains(vm.observedState) else {
                    throw StateStoreError.invalidState("vm \(id) is \(vm.observedState.rawValue)")
                }
                return try await satisfied(receipt, result: ["vmId": id, "state": vm.observedState.rawValue])
            }
            // A TerminationUnknown run is resolved by an explicit stop.
            guard [.running, .degraded, .terminationUnknown].contains(vm.observedState) else {
                throw StateStoreError.invalidState("vm \(id) is \(vm.observedState.rawValue)")
            }
            let operationID = receipt.operationId
            Task { await self.runStop(operationID: operationID, vmID: id, runID: run.id) }
            return receipt
        } catch {
            try? await operations.complete(
                id: receipt.operationId, state: .failed, checkpoint: "vm-stop-refused",
                errorCode: Self.code(error))
            throw error
        }
    }

    func runStop(operationID: String, vmID: String, runID: String) async {
        let innerID = UUID().uuidString.lowercased()
        do {
            try await state.advanceOperation(id: operationID, state: .running, checkpoint: "vm-stopping")
            let stopped = try await lifecycle.stop(ManagerStopRequest(
                vmID: vmID, runID: runID, operationID: innerID))
            if stopped.observedState == .stopped {
                try await operations.complete(
                    id: operationID, state: .succeeded, checkpoint: "vm-stopped",
                    resultJSON: try Self.result(["vmId": vmID, "runId": runID, "state": "Stopped"]))
            } else {
                let inner = try? await state.operation(id: innerID)
                try await operations.complete(
                    id: operationID, state: .failed, checkpoint: "vm-stop-failed",
                    errorCode: inner?.errorCode ?? "VM_STOP_UNCONFIRMED")
            }
        } catch {
            diagnostics?("vm.stop \(operationID) failed: \(error)")
            try? await operations.complete(
                id: operationID, state: .failed, checkpoint: "vm-stop-failed",
                errorCode: Self.code(error))
        }
    }

    // MARK: Recovery

    /// Startup, after `LifecycleManager.recover()`: requests whose background
    /// work was interrupted are settled by the VM's actual state. A VM still
    /// Starting/Stopping is being resumed by the lifecycle manager, so its
    /// request settles when that transition is decided.
    public func recover() async throws {
        for operation in try await state.nonterminalOperations(kinds: ["vm.start", "vm.stop"]) {
            guard let vmID = operation.vmID else { continue }
            let observed = try? await state.vm(id: vmID).observedState
            if observed == .starting || observed == .stopping {
                Task { await self.settleWhenDecided(operation) }
            } else {
                await settle(operation, observed: observed)
            }
        }
    }

    func settleWhenDecided(_ operation: OperationSnapshot,
                           pollNanoseconds: UInt64 = 500_000_000) async {
        guard let vmID = operation.vmID else { return }
        while true {
            let observed = try? await state.vm(id: vmID).observedState
            if observed != .starting && observed != .stopping {
                await settle(operation, observed: observed)
                return
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
    }

    private func settle(_ operation: OperationSnapshot, observed: VMObservedState?) async {
        guard let vmID = operation.vmID else { return }
        let wanted: VMObservedState = operation.kind == "vm.start" ? .running : .stopped
        if observed == wanted {
            let run = try? await currentRun(vmID)
            var result: [String: Any] = ["vmId": vmID, "state": wanted.rawValue]
            if wanted == .running, let run { result["runId"] = run.id }
            try? await operations.complete(
                id: operation.id, state: .succeeded,
                checkpoint: operation.kind == "vm.start" ? "vm-running" : "vm-stopped",
                resultJSON: try? Self.result(result))
        } else {
            try? await operations.complete(
                id: operation.id, state: .failed, checkpoint: "interrupted",
                errorCode: "VM_OPERATION_INTERRUPTED")
        }
    }

    // MARK: Helpers

    private func liveVM(_ id: String) async throws -> VMSnapshot {
        let vm = try await state.vm(id: id)
        guard vm.observedState != .deleted else { throw StateStoreError.notFound("vm \(id)") }
        guard vm.mode != .job else {
            throw StateStoreError.invalidState("job \(id) is managed by its job")
        }
        return vm
    }

    private func checkPrecondition(id: String, request: APIRequest) async throws {
        guard let tag = request.headers["if-match"] else { return }
        let spec = try await state.currentSpec(vmID: id)
        guard tag == VMGenerationETag.value(vmID: id, generation: spec.generation) else {
            throw VMDefinitionError.preconditionFailed
        }
    }

    private func currentRun(_ id: String) async throws -> RunSnapshot? {
        try await state.recoveryInventory().first { $0.vm.id == id }?.run
    }

    /// A request already satisfied completes its operation at once, so
    /// replays and polling behave like any other.
    private func satisfied(_ receipt: OperationReceipt,
                           result: [String: Any]) async throws -> OperationReceipt {
        try await operations.complete(
            id: receipt.operationId, state: .succeeded, checkpoint: "already-satisfied",
            resultJSON: try Self.result(result))
        return OperationReceipt(operationId: receipt.operationId,
                                state: OperationState.succeeded.rawValue, kind: receipt.kind,
                                resourceId: receipt.resourceId, replayed: false)
    }

    static func code(_ error: Error) -> String {
        switch error {
        case ManagerError.grantRequired: return "GRANT_REQUIRED"
        case ManagerError.operationInProgress: return "CONFLICT"
        case is ResourceAdmissionError: return "RESOURCE_ADMISSION_FAILED"
        // W18: the store's own capacity check is an admission refusal too.
        case StateStoreError.insufficientMemory, StateStoreError.insufficientDisk: return "RESOURCE_ADMISSION_FAILED"
        default: return VMDefinitionService.code(error)
        }
    }

    static func result(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func timestamp(_ date: Date) -> String { VMDefinitionService.timestamp(date) }
}
