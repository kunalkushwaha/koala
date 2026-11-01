import Foundation
import KoalaCore
import KoalaNetwork
import KoalaSystem

public actor ProductionVZWorker {
    private let bootstrap: WorkerBootstrap
    private let plan: WorkerLaunchPlan
    private let backend: any VirtualMachineBackend
    private let streamBinding: (any GuestExecutionStreamBinding)?
    private let journal: WorkerJournal
    public nonisolated let executionEngine: WorkerExecutionEngine
    /// Runs the guest transfer agent; nil when the backend has none.
    public nonisolated let transferBackend: (any GuestTransferBackend)?
    public nonisolated let streamHub: ExecutionStreamHub
    private let serial = BoundedSerialRing()
    private let serialMirror: BoundedSerialFileMirror?
    private var serialPipe: Pipe?
    private var phase: WorkerPhase = .starting
    private var helperStatus: WorkerHelperStatus = .absent
    private var termination: WorkerTerminationEvidence?
    private var networkAttachment: WorkerNetworkAttachment?
    private var stopWaiters: [CheckedContinuation<WorkerTerminationEvidence, Never>] = []

    public init(
        bootstrap: WorkerBootstrap, plan: WorkerLaunchPlan, journalURL: URL,
        inheritedJournalDescriptor: Int32? = nil,
        inheritedSerialDescriptor: Int32? = nil,
        backend: any VirtualMachineBackend = defaultVirtualMachineBackend(),
        executionBackend: (any GuestExecutionBackend)? = nil,
        streamController: (any ExecutionStreamControlling)? = nil,
        transferBackend: (any GuestTransferBackend)? = nil
    ) throws {
        try Self.validate(bootstrap: bootstrap, plan: plan)
        self.bootstrap = bootstrap; self.plan = plan; self.backend = backend
        self.transferBackend = transferBackend ?? (backend as? any GuestTransferBackend)
        serialMirror = inheritedSerialDescriptor.map {
            BoundedSerialFileMirror(descriptor: $0)
        }
        let workerJournal: WorkerJournal
        if let inheritedJournalDescriptor {
            workerJournal = try WorkerJournal(
                inheritedDescriptor: inheritedJournalDescriptor,
                runID: bootstrap.runId, workerID: bootstrap.workerInstanceId)
        } else {
            workerJournal = try WorkerJournal(
                url: journalURL, runID: bootstrap.runId,
                workerID: bootstrap.workerInstanceId)
        }
        journal = workerJournal
        let selectedExecutionBackend = executionBackend
            ?? (backend as? any GuestExecutionBackend)
            ?? UnavailableGuestExecutionBackend()
        streamBinding = selectedExecutionBackend as? any GuestExecutionStreamBinding
        let selectedStreamController = streamController
            ?? (selectedExecutionBackend as? any ExecutionStreamControlling)
            ?? UnavailableExecutionStreamController()
        let workerStreamHub = try ExecutionStreamHub(
            runID: bootstrap.runId, controller: selectedStreamController)
        streamHub = workerStreamHub
        executionEngine = try WorkerExecutionEngine(
            journal: workerJournal, backend: selectedExecutionBackend,
            streamHub: workerStreamHub)
    }

    /// Ends a start that cannot proceed before any VM exists. Only the fixed
    /// `code` is journaled; the worker reports stopped.
    @discardableResult
    public func failBeforeBoot(code: String) -> WorkerObservation {
        guard phase == .starting else { return observation() }
        _ = try? journal.append(kind: "boot-failed", payload: ["code": code], durable: true)
        termination = WorkerTerminationEvidence(
            confirmed: true, forced: false, observedState: "absent",
            serialBytes: 0, serialDiscardedBytes: 0)
        phase = .stopped
        _ = try? journal.append(kind: "stopped", payload: ["forced": "false"], durable: true)
        resolveStopWaiters(termination!)
        return observation()
    }

    /// Starts the VM. A run whose spec names secrets passes the material the
    /// worker read from `secret-input`; only its entry count is journaled.
    public func start(network: WorkerNetworkAttachment? = nil,
                      secrets: GuestSecretMaterial? = nil) async throws -> WorkerObservation {
        guard phase == .starting else {
            throw WorkerError.invalidPhase(phase.rawValue)
        }
        guard journal.highWater == 0 else {
            throw WorkerError.invalidPhase(phase.rawValue)
        }
        defer { secrets?.clear() }
        if let secrets, !secrets.isEmpty {
            guard backend is any GuestSecretDelivering else {
                failBeforeBoot(code: "SECRET_DELIVERY_UNSUPPORTED")
                throw WorkerError.invalidPlan("secret delivery unsupported")
            }
            try journal.append(kind: "secrets-received", payload: ["count": "\(secrets.count)"],
                               durable: true)
            if secrets.needsSecretDirectory {
                await (backend as? any GuestSecretDelivering)?.requireSecretDirectory()
            }
        }
        if let network, !network.activated {
            throw WorkerError.invalidPlan("network session is not activated")
        }
        networkAttachment = network
        if network != nil { helperStatus = .ready }
        if let binding = streamBinding {
            try await binding.bind(streamHub: streamHub)
        }
        try journal.append(kind: "starting", payload: ["profile": plan.profile.rawValue], durable: true)
        FaultPoints.hit("worker.starting")
        let pipe = Pipe(); serialPipe = pipe
        let ring = serial
        let mirror = serialMirror
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                ring.append(data)
                mirror?.append(data)
            }
        }
        do {
            try await backend.boot(
                plan: plan, serialOutput: pipe.fileHandleForWriting, network: network)
            await waitForPendingSerialData()
            let early = serial.snapshot
            if !early.data.isEmpty {
                try journal.append(
                    kind: "serial-observed", payload: ["bytes": "\(early.data.count)"], durable: false)
            }
            try await backend.verifyReadiness(
                profile: plan.profile, timeoutSeconds: plan.bootTimeoutSeconds)
            // C21: ready, but with failed units that aren't Koala's.
            if let noting = backend as? any GuestReadinessNoting,
               let units = await noting.readinessNote() {
                try journal.append(kind: "guest-degraded", payload: ["units": units], durable: true)
            }
            try journal.append(
                kind: "persistence-probe-ok",
                payload: ["profile": plan.profile.rawValue], durable: true)
            // Secrets are in place before the VM is ever reported ready.
            if let secrets, !secrets.isEmpty, let delivering = backend as? any GuestSecretDelivering {
                do { try await delivering.deliverSecrets(secrets) }
                catch { throw WorkerError.backend("SECRET_DELIVERY_FAILED") }
                try journal.append(kind: "secrets-delivered",
                                   payload: ["count": "\(secrets.count)"], durable: true)
            }
            await waitForPendingSerialData()
            phase = .ready
            try journal.append(kind: "ready", payload: ["profile": plan.profile.rawValue], durable: true)
            FaultPoints.hit("worker.ready")
            return observation()
        } catch {
            var payload = ["error": "\(error)"]
            // C21: why the guest isn't ready, for the start's failure reason.
            if case .guestNotReady(let reason)? = error as? WorkerError { payload["reason"] = reason }
            _ = try? journal.append(kind: "boot-failed", payload: payload, durable: true)
            let evidence = await stop(force: true)
            if !evidence.confirmed { phase = .terminationUnknown }
            throw error
        }
    }

    public func stop(force: Bool, graceSeconds: Int = 15) async -> WorkerTerminationEvidence {
        if let termination { return termination }
        if phase == .stopping {
            return await withCheckedContinuation { stopWaiters.append($0) }
        }
        phase = .stopping
        _ = try? journal.append(kind: "stopping", payload: ["forced": "\(force)"], durable: true)
        FaultPoints.hit("worker.stopping")
        await (backend as? any GuestSecretDelivering)?.clearSecrets()
        var usedForce = force
        do {
            if force {
                do { try await backend.forceStop() }
                catch {
                    let state = try await backend.observedState()
                    guard state == "stopped" || state == "absent" else { throw error }
                }
            }
            else {
                try await backend.gracefulStop(profile: plan.profile, timeoutSeconds: graceSeconds)
                if try await backend.observedState() != "stopped" {
                    usedForce = true; try await backend.forceStop()
                }
            }
            let state = try await backend.observedState()
            if let networkAttachment {
                try await networkAttachment.revoke()
                self.networkAttachment = nil; helperStatus = .stopped
            }
            try serialPipe?.fileHandleForWriting.close()
            try? await Task.sleep(for: .milliseconds(10))
            serialPipe?.fileHandleForReading.readabilityHandler = nil
            let snapshot = serial.snapshot
            let confirmed = state == "stopped" || state == "absent"
            let evidence = WorkerTerminationEvidence(
                confirmed: confirmed, forced: usedForce, observedState: state,
                serialBytes: snapshot.data.count, serialDiscardedBytes: snapshot.discardedBytes)
            termination = evidence; phase = confirmed ? .stopped : .terminationUnknown
            if confirmed {
                _ = try? journal.append(kind: "stopped", payload: ["forced": "\(usedForce)"], durable: true)
                FaultPoints.hit("worker.stopped")
            } else {
                _ = try? journal.append(kind: "termination-unknown", payload: ["state": state], durable: true)
            }
            resolveStopWaiters(evidence)
            return evidence
        } catch {
            if let networkAttachment {
                _ = try? await networkAttachment.revoke()
                self.networkAttachment = nil; helperStatus = .stopped
            }
            try? serialPipe?.fileHandleForWriting.close()
            serialPipe?.fileHandleForReading.readabilityHandler = nil
            let snapshot = serial.snapshot
            let evidence = WorkerTerminationEvidence(
                confirmed: false, forced: usedForce, observedState: "unavailable",
                serialBytes: snapshot.data.count, serialDiscardedBytes: snapshot.discardedBytes)
            termination = evidence; phase = .terminationUnknown
            _ = try? journal.append(kind: "termination-unknown", payload: ["error": "\(error)"], durable: true)
            resolveStopWaiters(evidence)
            return evidence
        }
    }

    private func resolveStopWaiters(_ evidence: WorkerTerminationEvidence) {
        let waiters = stopWaiters
        stopWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume(returning: evidence) }
    }

    /// C09F1: a restarted manager rebuilt this run's network; the VM keeps
    /// running and its NIC moves to the new helper's packet endpoint. The
    /// worker owns `descriptor` from here on.
    public func reattachNetwork(descriptor: Int32) async throws {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard phase == .ready || phase == .degraded, let old = networkAttachment,
              let backend = backend as? any NetworkReattaching else {
            try? handle.close()
            throw WorkerError.backend("network reattach: the VM has no network to rebuild")
        }
        do { try await backend.reattachNetwork(fileHandle: handle) }
        catch let error as WorkerError { try? handle.close(); throw error }
        catch {
            // L12B (#226): the control loop ends the worker, and so the VM,
            // on any error that isn't a WorkerError. A failed rebuild must
            // leave the VM running (the manager marks it Degraded).
            try? handle.close()
            throw WorkerError.backend("network reattach: \(type(of: error))")
        }
        networkAttachment = WorkerNetworkAttachment(fileHandle: handle, activated: true)
        helperStatus = .ready
        _ = try? await old.revoke()
        _ = try? journal.append(kind: "network-reattached", payload: [:], durable: true)
        FaultPoints.hit("worker.network-reattached")
    }

    /// W17B: the workload's figures from the guest. Never throws: a guest
    /// that is silent, slow or lying gives an unavailable answer.
    public func guestStatistics() async -> GuestStatistics {
        guard phase == .ready || phase == .degraded else { return .unavailable("the VM is not running") }
        guard let backend = backend as? any GuestStatisticsReporting else {
            return .unavailable("this VM's backend has no guest figures")
        }
        return await backend.guestStatistics()
    }

    /// L07G3: whether the running machine exited on its own (its hypervisor
    /// was killed or crashed). If so, journals it, cleans up with a forced
    /// stop and returns true: the worker process then ends, and the manager
    /// records the run as lost. Only while ready; a stop in progress is the
    /// stop's own business.
    public func checkMachineExited() async -> Bool {
        guard phase == .ready || phase == .degraded,
              let backend = backend as? any MachineExitObserving,
              await backend.machineExited(), phase == .ready || phase == .degraded else { return false }
        _ = try? journal.append(kind: "machine-exited", payload: [:], durable: true)
        _ = await stop(force: true)
        return true
    }

    /// C15: an execution's guest wrapper exited, but its result could not be
    /// read. The worker can't record a guessed outcome, and the manager
    /// records `lost` only for a run that has ended, so the VM is stopped
    /// as when its machine exits on its own: journalled, a forced stop, and
    /// the worker process ends. The manager records the VM `Failed` and its
    /// executions `lost`. Only while ready.
    public func checkUnrecordedResult() async -> Bool {
        guard phase == .ready || phase == .degraded,
              let backend = backend as? any MachineExitObserving,
              let execution = await backend.unrecordedResult(),
              phase == .ready || phase == .degraded else { return false }
        _ = try? journal.append(
            kind: "execution-result-unrecorded", payload: ["executionId": execution], durable: true)
        _ = await stop(force: true)
        return true
    }

    public func observation() -> WorkerObservation {
        let snapshot = serial.snapshot
        return WorkerObservation(
            phase: phase, profile: plan.profile, runId: bootstrap.runId,
            workerInstanceId: bootstrap.workerInstanceId,
            lastJournalSequence: journal.highWater, helperStatus: helperStatus,
            serialTail: snapshot.data, serialDiscardedBytes: snapshot.discardedBytes,
            termination: termination)
    }

    private func waitForPendingSerialData() async {
        for _ in 0..<20 {
            if !serial.snapshot.data.isEmpty { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func validate(bootstrap: WorkerBootstrap, plan: WorkerLaunchPlan) throws {
        let identity = try! NSRegularExpression(pattern: "^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$")
        func validID(_ value: String) -> Bool {
            identity.firstMatch(
                in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        guard bootstrap.schemaVersion == 1, bootstrap.type == "bootstrap",
              validID(bootstrap.vmId), validID(bootstrap.runId),
              validID(bootstrap.workerInstanceId), bootstrap.specGeneration > 0,
              bootstrap.protocolVersion.major == 1, bootstrap.protocolVersion.minor >= 2,
              bootstrap.deviceProfileMajor == Int(HostPlatform.deviceProfileMajor),
              bootstrap.sandbox.mechanism == HostPlatform.workerMechanism,
              Self.isLowerHex(bootstrap.sandbox.profileSHA256, count: 64) else {
            throw WorkerError.invalidBootstrap("identity or protocol")
        }
        guard Set(bootstrap.requiredFeatures).isSuperset(
                of: ["exec", "recovery", "execution-v1", "stream-v1"]),
              bootstrap.requiredFeatures.count == Set(bootstrap.requiredFeatures).count else {
            throw WorkerError.incompatible("required features")
        }
        let requiredRoles = ["bootstrap-manifest", "auth-secret", "control-listener",
                             "serial-output", "event-output", "execution-listener",
                             "stream-listener"]
        guard requiredRoles.allSatisfy({ bootstrap.descriptors[$0] != nil }),
              Set(bootstrap.descriptors.values).count == bootstrap.descriptors.count,
              bootstrap.descriptors.values.allSatisfy({ (3...1023).contains($0) }) else {
            throw WorkerError.invalidBootstrap("descriptor roles")
        }
        guard bootstrap.runtimeDigest == plan.runtimeDigest,
              bootstrap.runtimeDigest.hasPrefix("sha256:"),
              Self.isLowerHex(String(bootstrap.runtimeDigest.dropFirst(7)), count: 64) else {
            throw WorkerError.incompatible("runtime digest")
        }
        guard plan.runtimeProfile == plan.profile, plan.platform == HostPlatform.guest else {
            throw WorkerError.incompatible("runtime profile or platform")
        }
        guard plan.deviceProfileMajor == bootstrap.deviceProfileMajor,
              plan.guestProtocolMinimum.major == 1,
              plan.guestProtocolMinimum.minor <= 0,
              plan.guestProtocolMaximum.major == 1,
              plan.guestProtocolMaximum.minor >= 0,
              plan.adapterCommit == GuestAdapter.commit else {
            throw WorkerError.incompatible("device, guest protocol, or adapter identity")
        }
    }

    private static func isLowerHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}
