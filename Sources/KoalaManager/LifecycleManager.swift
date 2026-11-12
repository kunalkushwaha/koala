import Foundation
import KoalaSystem
import KoalaCore
import KoalaResources
import KoalaWorker

/// Collects a run's remaining execution output before its worker is
/// stopped for a terminal primary (W08A3). Bounded by `deadline`.
public protocol TerminalOutputDraining: Sendable {
    func drain(vmID: String, runID: String, handle: ManagedWorkerHandle,
               deadline: Duration) async
}

public actor LifecycleManager {
    private let store: StateStore
    private let admission: ResourceAdmissionController
    private let runtime: any WorkerRuntimeManaging
    private let control: any WorkerControlCommunicating
    private let journal: any WorkerJournalReading
    private let primary: (any PrimaryExecutionLaunching)?
    private let cleanup: (any JobCleanupScheduling)?
    private let configuration: ManagerConfiguration
    private var busyVMs: Set<String> = []
    /// Shared holds by `withReadyWorker` (exec start, attach, transfers,
    /// log ingestion). They never block each other; a lifecycle mutation
    /// blocks new ones and waits briefly for current ones (W08A3).
    private var readers: [String: Int] = [:]
    private var outputDrainer: (any TerminalOutputDraining)?
    private var runFinalizer: (@Sendable (String) async -> Void)?
    /// C09F1: runs whose network this manager has tried to rebuild.
    private var rebuildAttempted: Set<String> = []
    private var monitoredPrimaryRuns: Set<String> = []
    /// Recovered runs still booting or stopping, resumed after `recover()`.
    private var interrupted: [RecoveryRunSnapshot] = []
    private let secrets: (any GuestSecretResolving)?
    private let network: (any RunNetworkSessions)?

    public init(
        store: StateStore, admission: ResourceAdmissionController,
        runtime: any WorkerRuntimeManaging,
        control: any WorkerControlCommunicating = UnixWorkerControlClient(),
        journal: any WorkerJournalReading = StrictWorkerJournalReader(),
        primary: (any PrimaryExecutionLaunching)? = nil,
        cleanup: (any JobCleanupScheduling)? = nil,
        configuration: ManagerConfiguration = ManagerConfiguration(),
        secrets: (any GuestSecretResolving)? = nil,
        network: (any RunNetworkSessions)? = nil
    ) {
        self.store = store; self.admission = admission; self.runtime = runtime
        self.control = control; self.journal = journal; self.primary = primary
        self.cleanup = cleanup
        self.configuration = configuration
        self.secrets = secrets
        self.network = network
    }

    public func start(_ request: ManagerStartRequest) async throws -> VMSnapshot {
        try await enterExclusive(request.run.vmID)
        defer { leave(request.run.vmID) }
        guard request.run.ownerPID == nil, request.run.ownerStartIdentity == nil else {
            throw ManagerError.invalidIdentity("process observation must be bound after launch")
        }
        try Task.checkCancellation()
        // Share sources are revalidated before any run, lease or reservation
        // exists, and their descriptors stay open until the launch returns.
        let heldShares: [OpenedShareGrant]
        do {
            heldShares = try ShareGrantAuthorizer.revalidate(
                try await store.bootShareGrants(vmID: request.run.vmID))
        } catch let error as ShareGrantError {
            throw ManagerError.grantRequired(error.description)
        }
        defer { for share in heldShares { share.close() } }
        // Secret values are resolved before any run exists. A secret-free
        // spec performs no lookup and launches with no secret descriptor.
        // The same spec snapshot binds the secrets and the launch.
        let spec = try await store.currentSpec(vmID: request.run.vmID)
        let references = try SpecSecretReferences.from(normalizedJSON: spec.normalizedJSON)
        var material: GuestSecretMaterial?
        if !references.isEmpty {
            guard let secrets else {
                throw ManagerError.grantRequired("secret resolution is unavailable")
            }
            material = try await secrets.resolve(references)
        }
        defer { material?.clear() }
        _ = try await admission.admitRun(
            request.run, expectedFilesystemDevice: request.expectedFilesystemDevice)
        FaultPoints.hit("start.admitted")
        let run = try await store.run(id: request.run.id)
        let vm = try await store.vm(id: request.run.vmID)
        // S01B2A: the session is activated (every published listener bound)
        // before any worker exists; a refusal fails the run with no worker.
        var attachment: RunNetworkAttachment?
        if let network {
            do {
                attachment = try await network.open(vm: vm, run: run, spec: spec)
                if let attachment {
                    try await store.recordRunNetwork(RunNetworkRecord(
                        runID: run.id, policyDigest: attachment.policyDigest,
                        publishedJSON: attachment.publishedJSON, attachedAt: Self.timestamp()))
                    FaultPoints.hit("start.network-recorded")
                }
            } catch is CancellationError {
                await network.close(runID: run.id)
                try await cancelAdmittedStart(run: run, knownHandle: nil, launched: false)
                throw CancellationError()
            } catch {
                await network.close(runID: run.id)
                let code = (error as? RunNetworkError)?.code ?? "NETWORK_UNAVAILABLE"
                // The refusal's pointer and reason stay with the run.
                let detail: String
                switch error as? RunNetworkError {
                case .policyInvalid(let pointer, let reason): detail = "\(pointer): \(reason)"
                case .unavailable(let reason), .grantRequired(let reason): detail = reason
                case nil: detail = String(describing: error)
                }
                // C34: and with the start, so `koala start --wait` says why
                // (a broker grant refused, a policy that can't be used).
                return try await confirm(
                    run: run, operationID: request.run.operationID,
                    evidence: Self.evidence(source: "network", detail: detail),
                    disposition: .failed, failureCode: code,
                    failureReason: detail.isEmpty ? nil : String(detail.replacingOccurrences(of: "\0", with: "").prefix(250)))  // ≤ 1000 bytes
            }
        }
        let handle: ManagedWorkerHandle
        do {
            handle = try await runtime.launch(
                WorkerLaunchRequest(
                    vm: vm, run: run, spec: spec,
                    shareGrants: heldShares.map(\.record), secrets: material,
                    network: attachment))
        } catch is CancellationError {
            try await cancelAdmittedStart(run: run, knownHandle: nil)
            throw CancellationError()
        } catch let failure as WorkerLaunchFailure {
            switch failure {
            case .definitelyNotStarted(let reason):
                // L07G2: the reason is kept and logged; without it a refused
                // launch (a missing tool, a profile error) cannot be told apart.
                ManagerLog.write("run \(run.id): worker not started: \(reason)")
                // C35 (#320): and with the start, so `koala start --wait` says why.
                return try await confirm(
                    run: run, operationID: request.run.operationID,
                    evidence: Self.evidence(source: "launch", detail: reason),
                    disposition: .failed, failureCode: "WORKER_NOT_STARTED",
                    failureReason: reason.isEmpty ? nil : String(reason.replacingOccurrences(of: "\0", with: "").prefix(250)))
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
        FaultPoints.hit("start.launched")  // a live worker the store can't name yet
        do {
            try validate(handle: handle, run: run, requireProcessMatch: false)
            _ = try await store.bindRunProcessIdentity(
                runID: run.id, ownerInstanceID: run.ownerInstanceID,
                pid: handle.pid, startIdentity: handle.processStartIdentity)
            FaultPoints.hit("start.identity-bound")
            return try await awaitReadiness(
                vm: vm, run: run, spec: spec, handle: handle,
                operationID: request.run.operationID)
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
        try await enterExclusive(request.vmID)
        defer { leave(request.vmID) }
        return try await stopLocked(request)
    }

    /// S01B2A: a run whose network session failed (helper exit, protocol
    /// violation) is marked Degraded and its session closed, so the OS
    /// releases its listeners. A running run that had a session but has
    /// none in this manager (manager restart) is Degraded the same way.
    /// Networking is never restored without a new run.
    @discardableResult
    public func checkNetwork() async -> [(vmID: String, runID: String)] {
        guard let network, let inventory = try? await store.recoveryInventory() else { return [] }
        let failed = Set(await network.failedRuns())
        var degraded: [(vmID: String, runID: String)] = []
        for item in inventory where item.vm.observedState == .running && !busyVMs.contains(item.vm.id) {
            let lost: Bool
            var record: RunNetworkRecord?
            if failed.contains(item.run.id) {
                lost = true
            } else if let existing = try? await store.runNetwork(runID: item.run.id) {
                record = existing
                lost = await !network.hasSession(runID: item.run.id)
            } else {
                lost = false
            }
            guard lost else { continue }
            // C09F1: a session lost with a previous manager (no session in
            // this one, the helper did not fail under it) is rebuilt once.
            if let record, rebuildAttempted.insert(item.run.id).inserted,
               await rebuildNetwork(item, record: record, network: network) {
                continue
            }
            do {
                try enter(item.vm.id)
                defer { leave(item.vm.id) }
                _ = try await store.markRunDegraded(runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID)
                await network.close(runID: item.run.id)
                degraded.append((item.vm.id, item.run.id))
            } catch {
                continue
            }
        }
        return degraded
    }

    /// C09F1: a new session (new helper, same policy, the recorded host
    /// ports when free, broker grants on a new channel), its packet endpoint
    /// handed to the running worker, which swaps its NIC. The VM keeps
    /// running. Any failure closes the new session and returns false.
    private func rebuildNetwork(
        _ item: RecoveryRunSnapshot, record: RunNetworkRecord, network: any RunNetworkSessions
    ) async -> Bool {
        guard (try? enter(item.vm.id)) != nil else { return false }
        defer { leave(item.vm.id) }
        guard case .found(let handle) = await runtime.locate(item),
              (try? validate(handle: handle, run: item.run, requireProcessMatch: true)) != nil,
              let spec = try? await store.currentSpec(vmID: item.vm.id) else { return false }
        let attachment: RunNetworkAttachment
        do {
            guard let opened = try await network.reopen(
                vm: item.vm, run: item.run, spec: spec, publishedJSON: record.publishedJSON) else { return false }
            attachment = opened
        } catch {
            await network.close(runID: item.run.id)
            return false
        }
        defer { try? attachment.packet.close() }
        do {
            _ = try await control.reattachNetwork(handle, packet: attachment.packet.fileDescriptor)
            try await store.replaceRunNetwork(RunNetworkRecord(
                runID: item.run.id, policyDigest: attachment.policyDigest,
                publishedJSON: attachment.publishedJSON, attachedAt: Self.timestamp()))
            ManagerLog.write("network rebuilt for run \(item.run.id)")
            return true
        } catch {
            await network.close(runID: item.run.id)
            return false
        }
    }

    /// Notices workers that died while their VM was idle (W08C). A run whose
    /// worker is confirmed absent is reconciled to Failed (`WORKER_LOST`)
    /// exactly as at startup. An uncertain lookup changes nothing, and a busy
    /// VM is skipped until its operation ends. S04A2A: a `TerminationUnknown`
    /// run is checked too (a worker that died while its VM booted leaves one);
    /// only a confirmed absence, the same evidence startup uses, resolves it.
    @discardableResult
    public func checkLiveness() async -> [String] {
        guard let inventory = try? await store.recoveryInventory() else { return [] }
        let watched: Set<VMObservedState> = [.running, .degraded, .terminationUnknown]
        var reconciled: [String] = []
        for item in inventory where watched.contains(item.vm.observedState) {
            guard !busyVMs.contains(item.vm.id), (readers[item.vm.id] ?? 0) == 0 else { continue }
            guard case .confirmedAbsent = await runtime.locate(item) else { continue }
            guard (try? enter(item.vm.id)) != nil else { continue }
            defer { leave(item.vm.id) }
            // Re-read under the hold: the run may have changed meanwhile.
            guard let current = try? await store.recoveryItem(runID: item.run.id),
                  watched.contains(current.vm.observedState) else { continue }
            if (try? await reconcile(current)) != nil { reconciled.append(current.vm.id) }
        }
        return reconciled
    }

    /// C18: removes the directories an earlier manager left for runs whose
    /// termination is confirmed, each once `drain` (its console into the log
    /// spool) succeeds. A run the store doesn't know, or one not yet
    /// terminated, keeps its directory. Returns how many were removed.
    @discardableResult
    public func sweepFinishedRunDirectories(drain: @Sendable (String) async -> Bool) async -> Int {
        var removed = 0
        for runID in await runtime.runDirectories() {
            guard let run = try? await store.run(id: runID), run.terminationConfirmedAt != nil,
                  await drain(runID) else { continue }
            if await runtime.removeRunDirectory(runID: runID) { removed += 1 }
        }
        return removed
    }

    public func installOutputDrainer(_ drainer: any TerminalOutputDraining) {
        outputDrainer = drainer
    }

    /// W10E: called with the run ID after each confirmed termination.
    public func installRunFinalizer(_ finalizer: @escaping @Sendable (String) async -> Void) {
        runFinalizer = finalizer
    }

    public func withReadyWorker<T: Sendable>(
        vmID: String, runID: String,
        _ body: @Sendable (VMSnapshot, RunSnapshot, ManagedWorkerHandle) async throws -> T
    ) async throws -> T {
        guard !busyVMs.contains(vmID) else { throw ManagerError.operationInProgress(vmID) }
        readers[vmID, default: 0] += 1
        defer { releaseReader(vmID) }
        guard let item = try await store.recoveryItem(runID: runID), item.vm.id == vmID,
              [.running, .degraded].contains(item.vm.observedState) else {
            throw ManagerError.invalidIdentity("run is not current and available")
        }
        switch await runtime.locate(item) {
        case .found(let handle):
            try validate(handle: handle, run: item.run, requireProcessMatch: true)
            // L09F2: a worker that just died can leave its owner alive for a
            // moment (its supervisor waits for the namespace to empty), so the
            // socket refuses. That is an unavailable guest, as for an absent
            // worker, not an unknown error.
            let response: WorkerControlResponse
            do { response = try await control.status(handle) }
            catch let error as ManagerError { throw error }
            catch { throw ManagerError.control("worker control is unavailable: \(error)") }
            try await ingest(handle: handle, response: response)
            guard response.phase == .ready || response.phase == .degraded else {
                throw ManagerError.control("guest channel is unavailable")
            }
            return try await body(item.vm, item.run, handle)
        case .confirmedAbsent:
            throw ManagerError.control("worker is absent")
        case .uncertain:
            throw ManagerError.control("worker identity is uncertain")
        }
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
        if let live = try? await store.recoveryInventory() {
            await runtime.reconcileScratch(keeping: Set(live.map(\.run.id)))
        }
        let resumed = interrupted
        interrupted = []
        for item in resumed { Task { await self.resumeInterrupted(item) } }
        return results
    }

    private func stopLocked(_ request: ManagerStopRequest) async throws -> VMSnapshot {
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: request.operationID, vmID: request.vmID, runID: request.runID,
            kind: request.kind, createdAt: Self.timestamp()))
        FaultPoints.hit("stop.begun")
        guard let item = try await store.recoveryItem(runID: request.runID),
              item.vm.id == request.vmID else {
            throw ManagerError.invalidIdentity("run is not recoverable")
        }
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
            let unread: String?
            do {
                try validate(handle: handle, run: item.run, requireProcessMatch: true)
                response = try await control.stop(handle)
                unread = try await ingestStopped(handle: handle, response: response)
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
            FaultPoints.hit("stop.worker-stopped")  // stopped, not yet recorded
            return try await confirm(
                run: item.run, operationID: operationID,
                evidence: Self.evidence(
                    source: "worker-control", response: response, detail: unread),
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

    /// `launched: false` means no worker was ever launched for the run, so its
    /// absence is certain and is confirmed without a runtime lookup.
    private func cancelAdmittedStart(
        run: RunSnapshot, knownHandle: ManagedWorkerHandle?, launched: Bool = true
    ) async throws {
        let now = Self.timestamp()
        try await store.advanceOperation(
            id: try startOperationID(runID: run.id), state: .cancelled,
            checkpoint: "start-cancelled", completedAt: now)
        let cancelID = "cancel-\(UUID().uuidString.lowercased())"
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: cancelID, vmID: run.vmID, runID: run.id,
            kind: "cancel-start", createdAt: now))
        guard let item = try await store.recoveryItem(runID: run.id) else {
            throw ManagerError.invalidIdentity("cancelled run disappeared")
        }
        guard launched else {
            _ = try await confirm(
                run: item.run, operationID: cancelID,
                evidence: Self.evidence(source: "cancelled-before-launch"),
                disposition: .stopped, failureCode: nil)
            return
        }
        _ = try await resolveStop(
            item: item, operationID: cancelID, knownHandle: knownHandle)
    }

    private func reconcile(_ found: RecoveryRunSnapshot) async throws -> VMSnapshot {
        var item = found
        switch await runtime.locate(item) {
        case .found(let handle):
            do {
                if item.run.ownerPID == nil && item.run.ownerStartIdentity == nil {
                    // S04A1: launched, but the manager stopped before binding
                    // the worker's identity; bind the one it was spawned with.
                    item = item.with(run: try await store.bindRunProcessIdentity(
                        runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID,
                        pid: handle.pid, startIdentity: handle.processStartIdentity,
                        recovering: true))
                }
                try validate(handle: handle, run: item.run, requireProcessMatch: true)
                let response = try await control.status(handle)
                let unread = try await ingestStopped(handle: handle, response: response)
                return try await apply(
                    response: response, to: item, handle: handle, unread: unread)
            } catch {
                return try await reconcileUncertain(
                    item, detail: String(describing: error))
            }
        case .confirmedAbsent(let evidence):
            let operation = try await reconciliationOperation(for: item)
            let requestedStop = try await requestedStop(item)
            let stopped = item.vm.observedState == .stopping || requestedStop != nil
            // S04A1: a start the manager stopped in before any worker had
            // its identity bound never had a worker to lose.
            let interrupted = item.vm.observedState == .starting && item.run.ownerPID == nil
            return try await confirm(
                run: item.run, operationID: operation.id, evidence: evidence,
                disposition: stopped ? .stopped : .failed,
                failureCode: stopped ? nil : (interrupted ? "START_INTERRUPTED" : "WORKER_LOST"))
        case .uncertain(let reason):
            return try await reconcileUncertain(item, detail: reason)
        }
    }

    private func apply(
        response: WorkerControlResponse, to item: RecoveryRunSnapshot,
        handle: ManagedWorkerHandle, unread: String? = nil
    ) async throws -> VMSnapshot {
        switch (item.vm.observedState, response.phase) {
        case (.starting, .ready):
            let spec = try await store.currentSpec(vmID: item.vm.id)
            return try await finishStart(
                vm: item.vm, run: item.run, spec: spec, handle: handle)
        case (.running, .ready), (.degraded, .degraded):
            if item.vm.mode != .environment, primary != nil {
                schedulePrimaryMonitor(vmID: item.vm.id, runID: item.run.id)
            }
            return try await store.vm(id: item.vm.id)
        case (.starting, .starting), (.stopping, .stopping),
             // S04A1: the stop was recorded, but the manager stopped before
             // telling the worker; resuming it finishes the stop.
             (.stopping, .ready), (.stopping, .degraded):
            interrupted.append(item)
            return try await store.vm(id: item.vm.id)
        case (.running, .degraded):
            let degraded = try await store.markRunDegraded(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID)
            if item.vm.mode != .environment, primary != nil {
                schedulePrimaryMonitor(vmID: item.vm.id, runID: item.run.id)
            }
            return degraded
        case (.degraded, .ready):
            let recovered = try await store.markRunRecovered(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID)
            if item.vm.mode != .environment, primary != nil {
                schedulePrimaryMonitor(vmID: item.vm.id, runID: item.run.id)
            }
            return recovered
        case (.terminationUnknown, .ready), (.terminationUnknown, .degraded):
            let operation = try await reconciliationOperation(for: item)
            let reattached = try await store.markRunReattached(
                runID: item.run.id, ownerInstanceID: item.run.ownerInstanceID,
                operationID: operation.id,
                observedState: response.phase == .ready ? .running : .degraded,
                completedAt: Self.timestamp())
            if item.vm.mode != .environment, primary != nil {
                schedulePrimaryMonitor(vmID: item.vm.id, runID: item.run.id)
            }
            return reattached
        case (_, .stopped):
            let operation = try await reconciliationOperation(for: item)
            let requestedStop = try await requestedStop(item)
            let stopped = item.vm.observedState == .stopping || requestedStop != nil
            return try await confirm(
                run: item.run, operationID: operation.id,
                evidence: Self.evidence(
                    source: "recovery-control", response: response, detail: unread),
                disposition: stopped ? .stopped : .failed,
                failureCode: stopped ? nil : "WORKER_STOPPED_UNEXPECTEDLY")
        default:
            return try await reconcileUncertain(
                item, detail: "incompatible observed phases")
        }
    }

    /// Polls a launched worker until its boot is decided.
    private func awaitReadiness(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        handle: ManagedWorkerHandle, operationID: String
    ) async throws -> VMSnapshot {
        for attempt in 0..<configuration.readinessAttempts {
            try Task.checkCancellation()
            let response = try await control.status(handle)
            let unread = try await ingestStopped(handle: handle, response: response)
            switch response.phase {
            case .ready:
                return try await finishStart(
                    vm: vm, run: run, spec: spec, handle: handle)
            case .stopped:
                return try await confirm(
                    run: run, operationID: operationID,
                    evidence: Self.evidence(
                        source: "worker-control", response: response, detail: unread),
                    disposition: .failed, failureCode: "BOOT_FAILED",
                    failureReason: await bootFailureReason(runID: run.id))
            case .degraded:
                return try await makeUnknown(
                    run: run, operationID: operationID,
                    code: "BOOT_TERMINATION_UNCERTAIN")
            case .starting, .stopping:
                // `stopping` during a start is a failed boot being torn
                // down; its confirmed `stopped` follows (or the timeout).
                if attempt + 1 < configuration.readinessAttempts {
                    try await Task.sleep(
                        nanoseconds: configuration.readinessPollNanoseconds)
                }
            }
        }
        return try await makeUnknown(
            run: run, operationID: operationID, code: "BOOT_TIMEOUT")
    }

    /// A worker found still booting or stopping at recovery is driven to a
    /// decision in the background, exactly as the interrupted request would
    /// have been; callers observe the VM leaving Starting/Stopping.
    private func resumeInterrupted(_ item: RecoveryRunSnapshot) async {
        guard (try? enter(item.vm.id)) != nil else { return }
        defer { leave(item.vm.id) }
        guard let current = try? await store.recoveryItem(runID: item.run.id),
              let operation = current.activeOperation else { return }
        if current.vm.observedState == .stopping {
            _ = try? await resolveStop(item: current, operationID: operation.id)
            return
        }
        guard current.vm.observedState == .starting else { return }
        do {
            guard case .found(let handle) = await runtime.locate(current) else {
                _ = try await reconcile(current)
                return
            }
            try validate(handle: handle, run: current.run, requireProcessMatch: true)
            let spec = try await store.currentSpec(vmID: current.vm.id)
            _ = try await awaitReadiness(
                vm: current.vm, run: current.run, spec: spec, handle: handle,
                operationID: operation.id)
        } catch {
            _ = try? await makeUnknown(
                run: current.run, operationID: operation.id,
                code: "WORKER_CONTROL_UNKNOWN", detail: String(describing: error))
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

    private func finishStart(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        handle: ManagedWorkerHandle
    ) async throws -> VMSnapshot {
        guard vm.mode != .environment else {
            let ready = try await store.markRunReady(
                runID: run.id, ownerInstanceID: run.ownerInstanceID,
                completedAt: Self.timestamp())
            FaultPoints.hit("start.ready")
            return ready
        }
        guard let primary else {
            return try await failPrimaryStart(run: run, handle: handle)
        }
        let outcome: PrimaryExecutionOutcome
        do {
            outcome = try await primary.startPrimary(
                vm: vm, run: run, spec: spec, handle: handle)
        } catch {
            return try await makeUnknown(
                run: run, operationID: try await startOperationID(runID: run.id),
                code: "PRIMARY_OUTCOME_UNKNOWN")
        }
        switch outcome {
        case .running:
            let ready = try await store.markRunReady(
                runID: run.id, ownerInstanceID: run.ownerInstanceID,
                completedAt: Self.timestamp())
            FaultPoints.hit("start.ready")
            schedulePrimaryMonitor(vmID: vm.id, runID: run.id)
            return ready
        case .terminal:
            _ = try await store.markRunReady(
                runID: run.id, ownerInstanceID: run.ownerInstanceID,
                completedAt: Self.timestamp())
            return try await stopForPrimaryTerminal(
                vmID: vm.id, runID: run.id, knownHandle: handle)
        case .definitelyNotStarted:
            return try await failPrimaryStart(run: run, handle: handle)
        case .uncertain:
            return try await makeUnknown(
                run: run, operationID: try await startOperationID(runID: run.id),
                code: "PRIMARY_OUTCOME_UNKNOWN")
        }
    }

    private func failPrimaryStart(
        run: RunSnapshot, handle: ManagedWorkerHandle
    ) async throws -> VMSnapshot {
        let operationID = try await startOperationID(runID: run.id)
        do {
            let response = try await control.stop(handle)
            let unread = try await ingestStopped(handle: handle, response: response)
            guard response.phase == .stopped else {
                return try await makeUnknown(
                    run: run, operationID: operationID,
                    code: "PRIMARY_START_STOP_UNKNOWN")
            }
            return try await confirm(
                run: run, operationID: operationID,
                evidence: Self.evidence(
                    source: "primary-start", response: response, detail: unread),
                disposition: .failed, failureCode: "EXEC_START_FAILED",
                failureReason: await primary?.startFailureReason(runID: run.id))
        } catch {
            return try await makeUnknown(
                run: run, operationID: operationID,
                code: "PRIMARY_START_STOP_UNKNOWN")
        }
    }

    /// W10D: each poll is a reader, as an exec is, so it never refuses an
    /// exec or a stop (a stop waits at most for the poll, within the reader
    /// drain). It takes the exclusive hold only to act on a primary that
    /// ended or never started, and re-checks the run under it.
    private func monitorPrimary(vmID: String, runID: String) async {
        defer { monitoredPrimaryRuns.remove(runID) }
        guard let primary else { return }
        let current = { [store] () async throws -> RecoveryRunSnapshot? in
            try await store.recoveryItem(runID: runID).flatMap {
                $0.vm.id == vmID && [.running, .degraded].contains($0.vm.observedState) ? $0 : nil
            }
        }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: configuration.primaryPollNanoseconds)
            guard !busyVMs.contains(vmID) else { continue }  // a mutation is under way
            readers[vmID, default: 0] += 1
            let outcome: PrimaryExecutionOutcome
            do {
                defer { releaseReader(vmID) }
                guard let item = try await current() else { return }
                guard case .found(let handle) = await runtime.locate(item) else { return }
                try validate(handle: handle, run: item.run, requireProcessMatch: true)
                outcome = try await primary.queryPrimary(vm: item.vm, run: item.run, handle: handle)
            } catch {
                continue
            }
            guard outcome == .terminal || outcome == .definitelyNotStarted else { continue }
            do {
                try enter(vmID)
                defer { leave(vmID) }
                guard let item = try await current() else { return }
                guard case .found(let handle) = await runtime.locate(item) else { return }
                try validate(handle: handle, run: item.run, requireProcessMatch: true)
                if outcome == .terminal {
                    _ = try await stopForPrimaryTerminal(vmID: vmID, runID: runID, knownHandle: handle)
                } else {
                    _ = try await stopForPrimaryFailure(vmID: vmID, runID: runID, knownHandle: handle)
                }
                return
            } catch {
                continue  // the hold is taken (or the act failed): try again next tick
            }
        }
    }

    private func releaseReader(_ vmID: String) {
        readers[vmID, default: 1] -= 1
        if readers[vmID] == 0 { readers[vmID] = nil }
    }

    private func schedulePrimaryMonitor(vmID: String, runID: String) {
        guard monitoredPrimaryRuns.insert(runID).inserted else { return }
        Task { await self.monitorPrimary(vmID: vmID, runID: runID) }
    }

    private func stopForPrimaryTerminal(
        vmID: String, runID: String, knownHandle: ManagedWorkerHandle
    ) async throws -> VMSnapshot {
        // The worker's output hub ends with the worker: collect it first.
        await outputDrainer?.drain(vmID: vmID, runID: runID, handle: knownHandle,
                                   deadline: .seconds(10))
        let operationID = UUID().uuidString.lowercased()
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: operationID, vmID: vmID, runID: runID,
            kind: "stop", createdAt: Self.timestamp()))
        guard let item = try await store.recoveryItem(runID: runID), item.vm.id == vmID else {
            throw ManagerError.invalidIdentity("primary run disappeared")
        }
        return try await resolveStop(
            item: item, operationID: operationID, knownHandle: knownHandle)
    }

    private func stopForPrimaryFailure(
        vmID: String, runID: String, knownHandle: ManagedWorkerHandle
    ) async throws -> VMSnapshot {
        let operationID = UUID().uuidString.lowercased()
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: operationID, vmID: vmID, runID: runID,
            kind: "stop", createdAt: Self.timestamp()))
        let run = try await store.run(id: runID)
        do {
            let response = try await control.stop(knownHandle)
            let unread = try await ingestStopped(handle: knownHandle, response: response)
            guard response.phase == .stopped else {
                return try await makeUnknown(
                    run: run, operationID: operationID,
                    code: "PRIMARY_START_STOP_UNKNOWN")
            }
            return try await confirm(
                run: run, operationID: operationID,
                evidence: Self.evidence(
                    source: "primary-monitor", response: response, detail: unread),
                disposition: .failed, failureCode: "EXEC_START_FAILED",
                failureReason: await primary?.startFailureReason(runID: run.id))
        } catch {
            return try await makeUnknown(
                run: run, operationID: operationID,
                code: "PRIMARY_START_STOP_UNKNOWN")
        }
    }

    /// S04A2A: the stop requested for a run left `TerminationUnknown` (its
    /// worker was lost on the way, so the stop failed as unknown), or nil.
    /// Once the worker is confirmed gone or stopped, that stop is done.
    private func requestedStop(_ item: RecoveryRunSnapshot) async throws -> String? {
        guard item.vm.observedState == .terminationUnknown else { return nil }
        return try await store.requestedStopKind(runID: item.run.id)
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
        guard let operation = try await store.recoveryItem(runID: runID)?.activeOperation,
              operation.kind == "start" else {
            throw ManagerError.invalidIdentity("running start operation missing")
        }
        return operation.id
    }

    private func ingest(
        handle: ManagedWorkerHandle, response: WorkerControlResponse
    ) async throws {
        guard response.lastJournalSequence <= UInt64(Int64.max) else {
            throw ManagerError.journal("worker high-water overflow")
        }
        let reported = Int64(response.lastJournalSequence)
        let runID = handle.runID
        guard let records = try await Self.readPastReleases(
            through: reported,
            boundary: { [store] in try await store.run(id: runID).lastIngestedSequence },
            read: { [journal] after in try journal.events(from: handle, after: after, through: reported) })
        else { return }
        let highWater = try await store.ingestWorkerEvents(
            runID: handle.runID, events: records)
        guard highWater >= reported else {
            throw ManagerError.journal("journal does not reach authenticated high-water")
        }
        // C43 (#427): the store holds these records now, so their space in the
        // journal is freed; without that a run's journal fills after a few
        // thousand execs. A release that fails only leaves the space in use.
        try? journal.release(from: handle, through: reported)
    }

    /// C46 (#451): `ingest`, after a control answer that may be `stopped`.
    /// A worker that answered `stopped` has ended, so a journal that can't
    /// be read doesn't make its termination unknown: the termination is
    /// confirmed, and the executions the store didn't get end `lost`.
    /// Returns why the journal couldn't be read, for the evidence. Only the
    /// journal's own failure (`ManagerError.journal`) counts: a store error
    /// (`StateStoreError`: a conflict, a gap, SQLite) says nothing about the
    /// journal, so it is thrown, as is any other answer's ingest failure,
    /// and the termination stays to be confirmed (#453 review, finding 1).
    private func ingestStopped(
        handle: ManagedWorkerHandle, response: WorkerControlResponse
    ) async throws -> String? {
        do {
            try await ingest(handle: handle, response: response)
            return nil
        } catch ManagerError.journal(let reason) where response.phase == .stopped {
            return "journal unreadable: \(reason)"
        }
    }

    /// C46 (#422): closes the executions earlier managers left open in runs
    /// that have ended (startup). Returns how many ended `lost`.
    public func closeExecutionsOfEndedRuns() async throws -> Int {
        try await store.closeExecutionsOfEndedRuns().count
    }

    /// C52 (#463): the journal records after the store's boundary through
    /// REPORTED, or nil when the store already holds them. The boundary is read
    /// with an `await`, and another request's ingest can meanwhile store and
    /// release records past it (`journalReleased`). Then the boundary is read
    /// again: it has moved, since those records are stored. A boundary that
    /// hasn't moved means the journal was released past what the store holds,
    /// a real fault. The boundary only grows and stays below REPORTED, so this
    /// ends.
    static func readPastReleases(
        through reported: Int64,
        boundary: @Sendable () async throws -> Int64,
        read: @Sendable (Int64) throws -> [WorkerEventInput]
    ) async throws -> [WorkerEventInput]? {
        var previous: Int64?
        while true {
            let after = try await boundary()
            // C42 (#426): requests at once each ask for the high-water, then
            // ingest. Another request's ingest, from a later answer, can already
            // be past this one; the journal only grows, so that covers it.
            guard after < reported else { return nil }
            do { return try read(after) } catch ManagerError.journalReleased(let detail) {
                if let previous, after <= previous { throw ManagerError.journal(detail) }
                previous = after
            }
        }
    }

    /// C21: why the guest wasn't ready, as its worker journaled it, or nil.
    private func bootFailureReason(runID: String) async -> String? {
        guard let metadata = try? await store.latestWorkerEventMetadata(runID: runID, type: "boot-failed"),
              let object = try? JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any],
              let reason = object["reason"] as? String, !reason.isEmpty else { return nil }
        var bounded = reason.replacingOccurrences(of: "\0", with: " ")
        while bounded.utf8.count > 1024 { bounded.removeLast() }
        return bounded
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
        disposition: TerminationDisposition, failureCode: String?,
        failureReason: String? = nil
    ) async throws -> VMSnapshot {
        await ingestEndedJournal(run)
        let vm = try await store.confirmLifecycleTermination(
            runID: run.id, ownerInstanceID: run.ownerInstanceID,
            at: Self.timestamp(), evidence: evidence, operationID: operationID,
            disposition: disposition, failureCode: failureCode,
            failureReason: failureReason)
        FaultPoints.hit("termination.confirmed")  // recorded; scratch and network not yet released
        await runFinalizer?(run.id)
        // Termination is durably confirmed; the run's scratch clones and its
        // network session (and so every published listener) are unused.
        await runtime.releaseRunScratch(runID: run.id)
        // C18: the journal is applied and the console drained, so nothing
        // reads the run's directory again.
        _ = await runtime.removeRunDirectory(runID: run.id)
        await network?.close(runID: run.id)
        if vm.mode == .job { await cleanup?.notifyCleanup(vmID: vm.id) }
        return vm
    }

    /// S04A2A: what the worker journaled before it ended (an execution's
    /// start or result) is applied before the termination is recorded, so
    /// only executions still unfinished are marked lost. A journal that
    /// can't be read or applied leaves that to the termination, as before.
    private func ingestEndedJournal(_ run: RunSnapshot) async {
        guard let url = await runtime.journalLocation(runID: run.id),
              let current = try? await store.run(id: run.id),
              let records = try? journal.eventsAfterEnd(
                journal: url, runID: run.id, workerInstanceID: run.ownerInstanceID,
                after: current.lastIngestedSequence),
              !records.isEmpty else { return }
        _ = try? await store.ingestWorkerEvents(runID: run.id, events: records)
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

    /// Takes the VM for a lifecycle mutation: new readers are refused at
    /// once, current readers get up to `readerDrainNanoseconds` to finish.
    /// A reader still running after that only uses its handle, so the
    /// mutation proceeds; a reader's call then fails like any lost worker.
    private func enterExclusive(_ vmID: String) async throws {
        try enter(vmID)
        var waited: UInt64 = 0
        while (readers[vmID] ?? 0) > 0, waited < configuration.readerDrainNanoseconds {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 10_000_000
        }
    }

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
