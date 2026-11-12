import Crypto
import Foundation
import KoalaSystem
import KoalaAPI
import KoalaConfiguration
@_spi(Testing) import KoalaCore
@testable import KoalaExecution
import KoalaManager
import KoalaResources
import KoalaTransfer
import KoalaWorker
import Testing

private let observed = "2026-10-03T07:00:00.000Z"

private struct TestSampler: HostResourceSampling {
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 100_000,
            availableMemoryBytes: 90_000, memoryPressure: pressure,
            filesystemCapacityBytes: 100_000,
            filesystemAvailableBytes: 90_000, filesystemDevice: 9)
    }
}

private actor TestRuntime: WorkerRuntimeManaging {
    let handle: ManagedWorkerHandle
    init(_ handle: ManagedWorkerHandle) { self.handle = handle }
    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle { handle }
    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult { .found(handle) }
}

private struct TestControl: WorkerControlCommunicating {
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        controlResponse(handle, .ready)
    }
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        controlResponse(handle, .stopped)
    }
}

private struct TestJournal: WorkerJournalReading {
    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput] {
        [(Int64(1), "starting"), (Int64(2), "ready")].compactMap { item in
            let (number, kind) = item
            guard number > sequence, number <= highWater else { return nil }
            return WorkerEventInput(
                sequence: number, type: kind, metadata: Data("{}".utf8),
                receivedAt: observed)
        }
    }
}

private actor TestExecutions: WorkerExecutionCommunicating {
    let initial: WorkerExecutionState
    let initialReason: WorkerExecutionReason?
    let initialExit: Int32?
    let queryState: WorkerExecutionState
    let loseStartReceipt: Bool
    let cancelUnavailable: Bool
    private(set) var starts = 0
    private(set) var queries = 0
    private(set) var cancellations = 0

    init(
        initial: WorkerExecutionState = .completed,
        reason: WorkerExecutionReason? = .exited, exit: Int32? = 7,
        query: WorkerExecutionState? = nil, loseStartReceipt: Bool = false,
        cancelUnavailable: Bool = false
    ) {
        self.initial = initial; self.initialReason = reason; self.initialExit = exit
        self.queryState = query ?? initial
        self.loseStartReceipt = loseStartReceipt
        self.cancelUnavailable = cancelUnavailable
    }

    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        starts += 1
        if loseStartReceipt { throw TestExecutionError.receiptLost }
        return status(
            executionID, kind: kind, digest: try spec.digest(), state: initial,
            reason: initialReason, exit: initialExit)
    }

    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        queries += 1
        let reason: WorkerExecutionReason? = switch queryState {
        case .completed: .exited
        case .failed: .startFailed
        case .pending, .running: nil
        }
        return status(
            executionID, kind: kind, digest: requestDigest, state: queryState,
            reason: reason, exit: queryState == .completed ? 0 : nil)
    }

    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        cancellations += 1
        if cancelUnavailable { throw TestExecutionError.receiptLost }
        return status(
            executionID, kind: kind, digest: requestDigest, state: .completed,
            reason: .signaled, exit: nil, signal: 15)
    }

    func counts() -> (Int, Int) { (starts, queries) }
    func cancellationCount() -> Int { cancellations }
}

private enum TestExecutionError: Error { case receiptLost }

private actor TestExecutionClock: ExecutionTimeSource {
    private var value: Date
    init(_ value: Date) { self.value = value }
    func now() async -> Date { value }
    func sleep(until deadline: Date) async throws { throw CancellationError() }
    func set(_ value: Date) { self.value = value }
}

private actor TestAttachSession: LocalWebSocketSession {
    func attached() async throws -> LocalWebSocketOutbound { .text(Data()) }
    func receive(_ message: LocalWebSocketInbound) async throws
        -> [LocalWebSocketOutbound] { [] }
    func poll() async throws -> [LocalWebSocketOutbound] { [] }
    func detach() async {}
}

private actor TestStreams: WorkerStreamConnecting {
    private(set) var connections: [(String, UInt64?, Bool)] = []
    func connect(
        _ handle: ManagedWorkerHandle, executionID: String,
        afterSequence: UInt64?, wantsWrite: Bool
    ) async throws -> any LocalWebSocketSession {
        connections.append((executionID, afterSequence, wantsWrite))
        return TestAttachSession()
    }
    func count() -> Int { connections.count }
}

private struct ExecutionFixture {
    let root: URL
    let store: StateStore
    let manager: LifecycleManager
    let handle: ManagedWorkerHandle
    let primary: PrimaryExecutionCoordinator?

    static func make(
        mode: VMMode, executions: any WorkerExecutionCommunicating,
        installPrimary: Bool = false, imageUser: String? = "1000",
        primaryTimeoutSeconds: Int? = nil,
        jobIdentity: JobIdentity? = nil,
        id: String = UUID().uuidString.lowercased(),
        drainer: (any TerminalOutputDraining)? = nil,
        control: any WorkerControlCommunicating = TestControl(),
        journal: any WorkerJournalReading = TestJournal()
    ) async throws -> ExecutionFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-w01b-\(id)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try StateStore(root: root.appendingPathComponent("state"))
        let vmID = jobIdentity?.vmID ?? "vm-\(id.prefix(8))"
        let vmName = "vm-\(id.prefix(8))"
        let timeoutJSON = primaryTimeoutSeconds.map { ",\"timeoutSeconds\":\($0)" } ?? ""
        let normalized = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"\(vmName)","mode":"\(mode.rawValue)","profile":"lean",
        "image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
        "process":{"entrypoint":["/bin/app"],"arguments":["serve"]\(timeoutJSON)}}
        """.utf8)).canonicalData
        if let jobIdentity {
            _ = try await store.acceptJob(JobAcceptance(
                identity: jobIdentity, canonicalSpec: normalized,
                requestDigest: "job-digest-\(id)", resultJSON: Data("{}".utf8),
                createdAt: observed))
        }
        let createID = jobIdentity?.createOperationID ?? "create-\(id)"
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmName, mode: mode,
            cleanupPolicy: mode == .job ? .remove : .retain,
            normalizedSpec: normalized, imageDigest: "sha256:image",
            runtimeDigest: "sha256:runtime", profileID: "lean-v1",
            operationID: createID, createdAt: observed))
        _ = try await store.completeCreation(
            vmID: vmID, operationID: createID, completedAt: observed)
        let runID = jobIdentity?.runID ?? "run-\(id)"
        let workerID = "worker-\(id)"
        let handle = ManagedWorkerHandle(
            runID: runID, workerInstanceID: workerID, pid: 101,
            processStartIdentity: "101:1",
            controlSocket: root.appendingPathComponent("control.sock"),
            journal: root.appendingPathComponent("journal.jsonl"),
            reconnectSecret: Data(repeating: 4, count: 32))
        let admission = try ResourceAdmissionController(
            store: store, root: root, sampler: TestSampler(), budget: ResourceBudget(
                minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
                minimumDiskReserveBytes: 0, diskReservePercent: 0,
                leanOverheadBytes: 10, fullOverheadBytes: 20,
                jobGrowthBytes: 10, persistentGrowthBytes: 20,
                maximumConcurrentStarts: 2, maximumConcurrentPreparations: 1,
                sampleMaximumAgeSeconds: 10, pressureStopConcurrency: 1,
                pressureStopDeadlineSeconds: 1))
        let metadata = FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration(
                entrypoint: ["/image"], arguments: ["ignored"],
                environment: ["IMAGE=yes"], workingDirectory: "/work", user: imageUser)))
        let coordinator: PrimaryExecutionCoordinator? = installPrimary
            ? PrimaryExecutionCoordinator(store: store, metadata: metadata, worker: executions)
            : nil
        let manager = LifecycleManager(
            store: store, admission: admission, runtime: TestRuntime(handle),
            control: control, journal: journal, primary: coordinator,
            configuration: ManagerConfiguration(
                readinessAttempts: 2, readinessPollNanoseconds: 1,
                primaryPollNanoseconds: 1_000_000))
        if let drainer { await manager.installOutputDrainer(drainer) }
        _ = try await manager.start(ManagerStartRequest(
            run: RunCreation(
                id: runID, vmID: vmID,
                operationID: jobIdentity?.startOperationID ?? "start-\(id)",
                ownerInstanceID: workerID, createdAt: observed,
                leases: [], reservations: [
                    RunReservation(id: "guest-\(id)", kind: .guestMemory, bytes: 100),
                    RunReservation(id: "overhead-\(id)", kind: .hostOverhead, bytes: 10),
                    RunReservation(id: "growth-\(id)", kind: .diskGrowth, bytes: 10),
                ]), expectedFilesystemDevice: 9))
        return ExecutionFixture(
            root: root, store: store, manager: manager, handle: handle,
            primary: coordinator)
    }
}

private func controlResponse(
    _ handle: ManagedWorkerHandle, _ phase: WorkerControlPhase
) -> WorkerControlResponse {
    WorkerControlResponse(
        runId: handle.runID, workerInstanceId: handle.workerInstanceID,
        nonce: String(repeating: "a", count: 64), proof: String(repeating: "b", count: 64),
        phase: phase, lastJournalSequence: 2, helperStatus: .ready)
}

private func status(
    _ id: String, kind: WorkerExecutionKind, digest: String,
    state: WorkerExecutionState, reason: WorkerExecutionReason?, exit: Int32?,
    signal: Int32? = nil
) -> WorkerExecutionStatus {
    WorkerExecutionStatus(
        executionId: id, requestDigest: digest, kind: kind, state: state,
        reason: reason, exitCode: exit, signal: signal,
        observedAt: state == .pending ? nil : observed, lastJournalSequence: 2)
}

private func acceptedJobIdentity() -> JobIdentity {
    func id() -> String { UUID().uuidString.lowercased() }
    return JobIdentity(
        operationID: id(), vmID: id(), runID: id(), createOperationID: id(),
        startOperationID: id(), executionID: id(), executionOperationID: id(),
        writableDiskID: id())
}

private func stableUUID(_ input: String) -> String {
    var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
}

@Test func servicePersistsNonzeroExitAndReplaysWithoutSecondStart() async throws {
    let worker = TestExecutions()
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let metadata = FixedImageProcessMetadataProvider(ImageProcessMetadata(
        process: OCIProcessConfiguration(environment: ["IMAGE=yes"], workingDirectory: "/")))
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: metadata, worker: worker)
    let input = AdditionalExecutionInput(
        runID: fixture.handle.runID, arguments: ["/bin/false"])
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let first = try await service.create(
        vmID: vmID,
        input: input, idempotencyKey: "same",
        executionID: "11111111-1111-4111-8111-111111111111",
        operationID: "22222222-2222-4222-8222-222222222222")
    let replay = try await service.create(
        vmID: vmID, input: input, idempotencyKey: "same",
        executionID: "33333333-3333-4333-8333-333333333333",
        operationID: "44444444-4444-4444-8444-444444444444")
    #expect(first.executionId == replay.executionId)
    #expect(replay.replayed)
    #expect(await worker.counts().0 == 1)
    let view = try await service.get(id: first.executionId)
    #expect(view.state == "completed")
    #expect(view.reason == "exited")
    #expect(view.exitCode == 7)
    #expect(view.signal == nil)
    await #expect(throws: ExecutionServiceError.idempotencyConflict) {
        try await service.create(
            vmID: vmID,
            input: AdditionalExecutionInput(
                runID: fixture.handle.runID, arguments: ["/bin/true"]),
            idempotencyKey: "same")
    }
}

@Test func lostStartReceiptReturnsDurableIDsAndRetryQueriesSameExecution() async throws {
    let worker = TestExecutions(query: .completed, loseStartReceipt: true)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let input = AdditionalExecutionInput(
        runID: fixture.handle.runID, arguments: ["/bin/true"])
    let first = try await service.create(
        vmID: vmID, input: input, idempotencyKey: "lost",
        executionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        operationID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
    #expect(first.state == "pending")
    let retry = try await service.create(
        vmID: vmID, input: input, idempotencyKey: "lost")
    #expect(retry.executionId == first.executionId)
    #expect(retry.state == "completed")
    #expect(await worker.counts() == (1, 1))
}

@Test func staleRunAndInvalidDeadlineFailBeforeGuestDispatch() async throws {
    let worker = TestExecutions()
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    await #expect(throws: ExecutionServiceError.guestUnavailable) {
        try await service.create(
            vmID: vmID,
            input: AdditionalExecutionInput(runID: "stale", arguments: ["true"]),
            idempotencyKey: nil)
    }
    await #expect(throws: ExecutionServiceError.invalidArgument) {
        try await service.create(
            vmID: vmID,
            input: AdditionalExecutionInput(
                runID: fixture.handle.runID, arguments: ["true"], timeoutSeconds: 0),
            idempotencyKey: nil)
    }
    #expect(await worker.counts().0 == 0)
}

@Test func deadlineIsImmutableAcrossRetryAndExpiresAfterResumeRescan() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    let clock = TestExecutionClock(base)
    let enforcer = ExecutionEnforcer(
        store: fixture.store, lifecycle: fixture.manager,
        worker: worker, time: clock)
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())),
        worker: worker, enforcer: enforcer)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let input = AdditionalExecutionInput(
        runID: fixture.handle.runID, arguments: ["sleep", "100"],
        timeoutSeconds: 60)
    let first = try await service.create(
        vmID: vmID, input: input, idempotencyKey: "deadline",
        now: base,
        executionID: "11111111-1111-4111-8111-111111111111",
        operationID: "22222222-2222-4222-8222-222222222222")
    let initialDeadline = try #require(
        try await service.get(id: first.executionId).deadlineAt)
    let replay = try await service.create(
        vmID: vmID, input: input, idempotencyKey: "deadline",
        now: base.addingTimeInterval(3_600))
    #expect(replay.replayed && replay.executionId == first.executionId)
    #expect(try await service.get(id: first.executionId).deadlineAt == initialDeadline)

    await clock.set(base.addingTimeInterval(61))
    try await enforcer.notifyResumeOrWallClockChange()
    for _ in 0..<100 {
        if try await service.get(id: first.executionId).state == "failed" { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let expired = try await service.get(id: first.executionId)
    #expect(expired.state == "failed" && expired.reason == "timed_out")
    #expect(expired.signal == 15 && !expired.vmStoppedForEnforcement)
    #expect(await worker.cancellationCount() == 1)
}

@Test func alreadyDueAdmissionEnforcesAfterLifecycleLockIsReleased() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    let clock = TestExecutionClock(base.addingTimeInterval(2))
    let enforcer = ExecutionEnforcer(
        store: fixture.store, lifecycle: fixture.manager,
        worker: worker, time: clock)
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())),
        worker: worker, enforcer: enforcer)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let execution = try await service.create(
        vmID: vmID,
        input: AdditionalExecutionInput(
            runID: fixture.handle.runID, arguments: ["sleep", "100"],
            timeoutSeconds: 1),
        idempotencyKey: nil, now: base)
    for _ in 0..<100 {
        if try await service.get(id: execution.executionId).state == "failed" { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(try await service.get(id: execution.executionId).reason == "timed_out")
    #expect(await worker.cancellationCount() == 1)
}

@Test func cancelWinsDeadlineRaceAndReplaysOneDurableOperation() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    let clock = TestExecutionClock(base)
    let enforcer = ExecutionEnforcer(
        store: fixture.store, lifecycle: fixture.manager,
        worker: worker, time: clock)
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())),
        worker: worker, enforcer: enforcer)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let execution = try await service.create(
        vmID: vmID,
        input: AdditionalExecutionInput(
            runID: fixture.handle.runID, arguments: ["sleep", "100"],
            timeoutSeconds: 60),
        idempotencyKey: nil, now: base)
    let cancellation = try await service.cancel(
        id: execution.executionId, idempotencyKey: "cancel")
    let replay = try await service.cancel(
        id: execution.executionId, idempotencyKey: "cancel")
    #expect(replay.replayed && replay.operationId == cancellation.operationId)
    await clock.set(base.addingTimeInterval(61))
    try await enforcer.notifyResumeOrWallClockChange()
    for _ in 0..<100 {
        if try await service.get(id: execution.executionId).state == "failed" { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let result = try await service.get(id: execution.executionId)
    #expect(result.reason == "cancelled" && result.signal == 15)
    #expect(await worker.cancellationCount() == 1)
}

@Test func pendingEnforcementResumesAfterManagerRestartAndUnavailableGuestStopsVM() async throws {
    let worker = TestExecutions(
        initial: .running, reason: nil, exit: nil, cancelUnavailable: true)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let execution = try await service.create(
        vmID: vmID,
        input: AdditionalExecutionInput(
            runID: fixture.handle.runID, arguments: ["sleep", "100"]),
        idempotencyKey: nil, now: base)
    let intent = try await fixture.store.executionIntent(id: execution.executionId)
    _ = try await fixture.store.beginExecutionEnforcement(
        ExecutionEnforcementAcceptance(
            executionID: execution.executionId,
            operationID: "33333333-3333-4333-8333-333333333333",
            reason: .cancelled,
            requestedAt: ExecutionService.timestamp(base)))
    #expect(intent.requestDigest.count == 64)

    let restarted = ExecutionEnforcer(
        store: fixture.store, lifecycle: fixture.manager,
        worker: worker, time: TestExecutionClock(base))
    try await restarted.start()
    for _ in 0..<100 {
        if try await fixture.store.execution(id: execution.executionId).state == .failed { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let result = try await fixture.store.execution(id: execution.executionId)
    #expect(result.reason == .cancelled && result.exitCode == nil && result.signal == nil)
    #expect(result.vmStoppedForEnforcement)
    #expect(try await fixture.store.vm(id: vmID).observedState == .stopped)
    #expect(try await fixture.store.executionEnforcement(
        executionID: execution.executionId)?.checkpoint == .completed)
    #expect(await worker.cancellationCount() == 1)
}

@Test func restartAfterKillOrStopCheckpointDoesNotResignalGuest() async throws {
    for checkpoint in [
        ExecutionEnforcementCheckpoint.killSent,
        ExecutionEnforcementCheckpoint.vmStopping,
    ] {
        let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
        let fixture = try await ExecutionFixture.make(
            mode: .environment, executions: worker)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let service = ExecutionService(
            store: fixture.store, lifecycle: fixture.manager,
            metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
                process: OCIProcessConfiguration())), worker: worker)
        let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
        let execution = try await service.create(
            vmID: vmID,
            input: AdditionalExecutionInput(
                runID: fixture.handle.runID, arguments: ["sleep", "100"]),
            idempotencyKey: nil)
        _ = try await fixture.store.beginExecutionEnforcement(
            ExecutionEnforcementAcceptance(
                executionID: execution.executionId,
                operationID: UUID().uuidString.lowercased(),
                reason: .cancelled,
                requestedAt: ExecutionService.timestamp(Date())))
        _ = try await fixture.store.advanceExecutionEnforcement(
            executionID: execution.executionId, checkpoint: checkpoint)
        let restarted = ExecutionEnforcer(
            store: fixture.store, lifecycle: fixture.manager,
            worker: worker, time: TestExecutionClock(Date()))
        try await restarted.start()
        for _ in 0..<100 {
            if try await fixture.store.execution(id: execution.executionId).state == .failed {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await fixture.store.execution(id: execution.executionId).reason
            == .cancelled)
        #expect(await worker.cancellationCount() == 0)
    }
}

@Test func routesRequireRunAndExposeExplicitNullResultFields() async throws {
    let worker = TestExecutions()
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let router = APIRouter(routes: ExecutionRoutes.make(service: service))
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let invalid = await router.route(APIRequest(
        method: "POST", path: "/v1/vms/\(vmID)/executions",
        headers: ["content-type": "application/json"],
        body: Data("{\"arguments\":[\"true\"]}".utf8)))
    #expect(invalid.status == 400)
    let accepted = await router.route(APIRequest(
        method: "POST", path: "/v1/vms/\(vmID)/executions",
        headers: ["content-type": "application/json"],
        body: Data("{\"runId\":\"\(fixture.handle.runID)\",\"arguments\":[\"true\"]}".utf8)))
    #expect(accepted.status == 202)
    let receipt = try JSONDecoder().decode(ExecutionReceipt.self, from: accepted.body)
    let result = await router.route(APIRequest(
        method: "GET", path: "/v1/executions/\(receipt.executionId)"))
    #expect(result.status == 200)
    let json = try #require(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
    #expect(json.keys.contains("signal"))
    #expect(json["signal"] is NSNull)
    #expect(json.keys.contains("deadlineAt"))
}

@Test func cancellationRouteReturnsReplayableOperationAndTerminalHostReason() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let router = APIRouter(routes: ExecutionRoutes.make(service: service))
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let created = await router.route(APIRequest(
        method: "POST", path: "/v1/vms/\(vmID)/executions",
        headers: ["content-type": "application/json"],
        body: Data("{\"runId\":\"\(fixture.handle.runID)\",\"arguments\":[\"sleep\",\"100\"]}".utf8)))
    let execution = try JSONDecoder().decode(ExecutionReceipt.self, from: created.body)
    let first = await router.route(APIRequest(
        method: "POST", path: "/v1/executions/\(execution.executionId)/cancel",
        headers: [
            "content-type": "application/json",
            "idempotency-key": "same-cancel",
        ], body: Data("{}".utf8)))
    let second = await router.route(APIRequest(
        method: "POST", path: "/v1/executions/\(execution.executionId)/cancel",
        headers: [
            "content-type": "application/json",
            "idempotency-key": "same-cancel",
        ], body: Data("{}".utf8)))
    #expect(first.status == 202 && second.status == 202)
    let firstReceipt = try JSONDecoder().decode(
        ExecutionCancellationReceipt.self, from: first.body)
    let secondReceipt = try JSONDecoder().decode(
        ExecutionCancellationReceipt.self, from: second.body)
    #expect(firstReceipt.operationId == secondReceipt.operationId)
    #expect(secondReceipt.replayed)
    for _ in 0..<100 {
        if try await service.get(id: execution.executionId).state == "failed" { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(try await service.get(id: execution.executionId).reason == "cancelled")
}

@Test func attachAuthorizesDurableExecutionAndCurrentRunBeforeReservation() async throws {
    let worker = TestExecutions()
    let streams = TestStreams()
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker, streams: streams)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let receipt = try await service.create(
        vmID: vmID,
        input: AdditionalExecutionInput(
            runID: fixture.handle.runID, arguments: ["/bin/true"]),
        idempotencyKey: nil)

    let stale = await service.attach(APIRequest(
        method: "GET", path: "/v1/executions/\(receipt.executionId)/attach",
        query: ["runId": "stale", "write": "false"]))
    guard case .rejected(let staleResponse) = stale else {
        Issue.record("stale run was accepted")
        return
    }
    #expect(staleResponse.status == 409)
    #expect(await streams.count() == 0)

    let invalid = await service.attach(APIRequest(
        method: "GET", path: "/v1/executions/\(receipt.executionId)/attach",
        query: [
            "runId": fixture.handle.runID, "write": "true", "cursor": "invalid",
        ]))
    guard case .rejected(let invalidResponse) = invalid else {
        Issue.record("invalid cursor was accepted")
        return
    }
    #expect(invalidResponse.status == 400)
    #expect(await streams.count() == 0)

    let current = await service.attach(APIRequest(
        method: "GET", path: "/v1/executions/\(receipt.executionId)/attach",
        query: [
            "runId": fixture.handle.runID, "write": "true", "cursor": "41",
        ]))
    guard case .accepted = current else {
        Issue.record("current execution attach was rejected")
        return
    }
    #expect(await streams.count() == 1)
    #expect(await streams.connections.first?.0 == receipt.executionId)
    #expect(await streams.connections.first?.1 == 41)
    #expect(await streams.connections.first?.2 == true)
}

@Test func modeLifecycleStartsStopsAndSkipsPrimaryAsSpecified() async throws {
    let fast = TestExecutions()
    let job = try await ExecutionFixture.make(
        mode: .job, executions: fast, installPrimary: true)
    defer { try? FileManager.default.removeItem(at: job.root) }
    let jobVM = try await job.store.vm(id: (try await job.store.run(id: job.handle.runID)).vmID)
    #expect(jobVM.observedState == .deleting)
    #expect(await fast.counts().0 == 1)
    let jobRun = try await job.store.run(id: job.handle.runID)
    let jobSpec = try await job.store.currentSpec(vmID: jobRun.vmID)
    let jobPrimary = try #require(job.primary)
    #expect(try await jobPrimary.startPrimary(
        vm: jobVM, run: jobRun, spec: jobSpec, handle: job.handle) == .terminal)
    #expect(await fast.counts().0 == 1)
    let legacyPrimary = try #require(
        try await job.store.primaryExecution(runID: jobRun.id))
    #expect(legacyPrimary.id == stableUUID("primary-execution:\(jobRun.id)"))
    #expect(legacyPrimary.operationID == stableUUID("primary-operation:\(jobRun.id)"))

    let failedWorker = TestExecutions(initial: .failed, reason: .startFailed, exit: nil)
    let failed = try await ExecutionFixture.make(
        mode: .service, executions: failedWorker, installPrimary: true)
    defer { try? FileManager.default.removeItem(at: failed.root) }
    let failedVM = try await failed.store.vm(
        id: (try await failed.store.run(id: failed.handle.runID)).vmID)
    #expect(failedVM.observedState == .failed)

    let invalidProcessWorker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let invalidProcess = try await ExecutionFixture.make(
        mode: .service, executions: invalidProcessWorker,
        installPrimary: true, imageUser: "missing")
    defer { try? FileManager.default.removeItem(at: invalidProcess.root) }
    let invalidProcessRun = try await invalidProcess.store.run(id: invalidProcess.handle.runID)
    let invalidProcessVM = try await invalidProcess.store.vm(id: invalidProcessRun.vmID)
    let invalidProcessOperation = try await invalidProcess.store.operation(
        id: invalidProcessRun.id.replacingOccurrences(of: "run-", with: "start-"))
    #expect(invalidProcessVM.observedState == .failed)
    #expect(invalidProcessOperation.errorCode == "EXEC_START_FAILED")
    #expect(await invalidProcessWorker.counts().0 == 0)

    let environmentWorker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let environment = try await ExecutionFixture.make(
        mode: .environment, executions: environmentWorker, installPrimary: true)
    defer { try? FileManager.default.removeItem(at: environment.root) }
    let environmentVM = try await environment.store.vm(
        id: (try await environment.store.run(id: environment.handle.runID)).vmID)
    #expect(environmentVM.observedState == .running)
    #expect(await environmentWorker.counts().0 == 0)
}

@Test func jobPrimaryUsesAcceptedIdentityAndReplaysAfterOuterCompletion() async throws {
    let identity = acceptedJobIdentity()
    let worker = TestExecutions()
    let fixture = try await ExecutionFixture.make(
        mode: .job, executions: worker, installPrimary: true,
        jobIdentity: identity)
    defer { try? FileManager.default.removeItem(at: fixture.root) }

    let execution = try #require(
        try await fixture.store.primaryExecution(runID: identity.runID))
    #expect(execution.id == identity.executionID)
    #expect(execution.operationID == identity.executionOperationID)
    #expect(await worker.counts() == (1, 0))

    _ = try await fixture.store.completeJob(
        operationID: identity.operationID, state: .succeeded,
        checkpoint: "cleanup-complete", resultJSON: Data("{}".utf8),
        errorCode: nil, completedAt: observed,
        idempotencyExpiresAt: "2026-10-04T07:00:00.000Z")
    let replacement = PrimaryExecutionCoordinator(
        store: fixture.store,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let vm = try await fixture.store.vm(id: identity.vmID)
    let run = try await fixture.store.run(id: identity.runID)
    #expect(try await replacement.queryPrimary(
        vm: vm, run: run, handle: fixture.handle) == .terminal)
    #expect(await worker.counts() == (1, 0))
    #expect(try await fixture.store.jobIntent(runID: identity.runID)?.state == "done")
}

@Test func conflictingJobPrimaryIdentityFailsBeforeWorkerDispatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w03c2a-conflict-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let identity = acceptedJobIdentity()
    let normalized = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"conflict","mode":"job","profile":"lean",
    "image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
    "process":{"entrypoint":["/bin/true"]}}
    """.utf8)).canonicalData
    _ = try await store.acceptJob(JobAcceptance(
        identity: identity, canonicalSpec: normalized, requestDigest: "conflict-digest",
        resultJSON: Data("{}".utf8), createdAt: observed))
    _ = try await store.createVM(VMCreation(
        id: identity.vmID, name: "conflict", mode: .job, cleanupPolicy: .remove,
        normalizedSpec: normalized, imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: identity.createOperationID, createdAt: observed))
    _ = try await store.completeCreation(
        vmID: identity.vmID, operationID: identity.createOperationID,
        completedAt: observed)
    let workerID = UUID().uuidString.lowercased()
    let run = try await store.beginRun(RunCreation(
        id: identity.runID, vmID: identity.vmID,
        operationID: identity.startOperationID, ownerInstanceID: workerID,
        createdAt: observed, leases: [], reservations: []))
    let conflicting = WorkerExecutionSpec(argv: ["/bin/false"])
    _ = try await store.beginExecution(ExecutionAcceptance(
        id: UUID().uuidString.lowercased(), vmID: identity.vmID,
        runID: identity.runID, operationID: UUID().uuidString.lowercased(),
        kind: .primary, canonicalRequest: try conflicting.canonicalData(),
        requestDigest: try conflicting.digest(), createdAt: observed,
        readyGuestChannel: true))

    let worker = TestExecutions()
    let coordinator = PrimaryExecutionCoordinator(
        store: store,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
    let handle = ManagedWorkerHandle(
        runID: identity.runID, workerInstanceID: workerID, pid: 101,
        processStartIdentity: "101:1", controlSocket: root.appendingPathComponent("control.sock"),
        journal: root.appendingPathComponent("journal.jsonl"),
        reconnectSecret: Data(repeating: 7, count: 32))
    await #expect(throws: StateStoreError.self) {
        try await coordinator.startPrimary(
            vm: store.vm(id: identity.vmID), run: run,
            spec: store.currentSpec(vmID: identity.vmID), handle: handle)
    }
    #expect(await worker.counts() == (0, 0))
}

@Test func primaryProcessTimeoutIsPersistedAsHostDeadline() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(
        mode: .service, executions: worker, installPrimary: true,
        primaryTimeoutSeconds: 60)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let primary = try #require(try await fixture.store.primaryExecution(runID: run.id))
    #expect(primary.state == .running)
    #expect(primary.deadlineAt != nil)
}

@Test func serviceWithoutPrimaryCoordinatorFailsClosed() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(
        mode: .service, executions: worker, installPrimary: false)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let vm = try await fixture.store.vm(id: run.vmID)
    let operation = try await fixture.store.operation(
        id: run.id.replacingOccurrences(of: "run-", with: "start-"))
    #expect(vm.observedState == .failed)
    #expect(run.terminationConfirmedAt != nil)
    #expect(operation.state == .failed)
    #expect(operation.errorCode == "EXEC_START_FAILED")
    #expect(await worker.counts().0 == 0)
}

@Test func runningServicePrimaryIsMonitoredToTerminalStop() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil, query: .completed)
    let fixture = try await ExecutionFixture.make(
        mode: .service, executions: worker, installPrimary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    for _ in 0..<100 {
        if try await fixture.store.vm(id: vmID).observedState == .stopped { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(try await fixture.store.vm(id: vmID).observedState == .stopped)
    #expect(await worker.counts().1 >= 1)
}

@Test func monitoredPrimaryStartFailureFailsServiceVM() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil, query: .failed)
    let fixture = try await ExecutionFixture.make(
        mode: .service, executions: worker, installPrimary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let run = try await fixture.store.run(id: fixture.handle.runID)
    for _ in 0..<100 {
        if try await fixture.store.vm(id: run.vmID).observedState == .failed { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(try await fixture.store.vm(id: run.vmID).observedState == .failed)
    let primary = try #require(try await fixture.store.primaryExecution(runID: run.id))
    #expect(try await fixture.store.execution(id: primary.id).reason == .startFailed)
    #expect(await worker.counts().1 >= 1)
}

@Test func transferOpenerResolvesOnlyTheCurrentReadyWorker() async throws {
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: TestExecutions())
    let vm = try #require(try await fixture.store.recoveryInventory().first).vm
    let target = try await WorkerTransferChannelOpener.lifecycleTarget(
        fixture.manager, vmID: vm.id, runID: fixture.handle.runID)
    #expect(target == WorkerTransferTarget(
        streamSocket: fixture.handle.streamSocket, reconnectSecret: fixture.handle.reconnectSecret,
        runID: fixture.handle.runID, workerInstanceID: fixture.handle.workerInstanceID))
    await #expect(throws: (any Error).self) {
        _ = try await WorkerTransferChannelOpener.lifecycleTarget(
            fixture.manager, vmID: vm.id, runID: "run-stale")
    }
    await #expect(throws: (any Error).self) {
        _ = try await WorkerTransferChannelOpener.lifecycleTarget(
            fixture.manager, vmID: "vm-missing", runID: fixture.handle.runID)
    }
}


/// Records drains and the VM state each one saw.
private final class RecordingDrainer: TerminalOutputDraining, @unchecked Sendable {
    let store: StateStore
    private let lock = NSLock()
    private(set) var states: [VMObservedState] = []
    init(store: StateStore) { self.store = store }
    func drain(vmID: String, runID: String, handle: ManagedWorkerHandle, deadline: Duration) async {
        let state = (try? await store.vm(id: vmID).observedState) ?? .deleted
        lock.withLock { states.append(state) }
    }
}

// W08A3: a terminal primary's output is drained before its worker stops.
@Test func terminalPrimaryOutputIsDrainedBeforeTheStop() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil, query: .completed)
    let id = UUID().uuidString.lowercased()
    final class Late: TerminalOutputDraining, @unchecked Sendable {
        let lock = NSLock(); var inner: RecordingDrainer?
        func drain(vmID: String, runID: String, handle: ManagedWorkerHandle, deadline: Duration) async {
            // The stop waits on this drain, so waiting for the recorder
            // cannot let the VM stop first.
            for _ in 0..<500 where lock.withLock({ inner }) == nil {
                try? await Task.sleep(for: .milliseconds(2))
            }
            await lock.withLock { inner }?.drain(vmID: vmID, runID: runID, handle: handle, deadline: deadline)
        }
    }
    let late = Late()
    let fixture = try await ExecutionFixture.make(
        mode: .service, executions: worker, installPrimary: true, id: id, drainer: late)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let recorder = RecordingDrainer(store: fixture.store)
    late.lock.withLock { late.inner = recorder }
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    for _ in 0..<200 {
        if try await fixture.store.vm(id: vmID).observedState == .stopped { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(try await fixture.store.vm(id: vmID).observedState == .stopped)
    #expect(recorder.states == [.running], "drained once, while the VM still ran")
}

// MARK: W10D: a primary-monitor poll must not refuse exec or stop

/// A primary that keeps running; `close()` holds every later query open
/// (a poll in progress) until `open()`.
private actor GatedQueryExecutions: WorkerExecutionCommunicating {
    private var closed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func close() { closed = true }
    func open() { closed = false; for waiter in waiting { waiter.resume() }; waiting.removeAll() }
    func inFlight() -> Int { waiting.count }

    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        status(executionID, kind: kind, digest: try spec.digest(), state: .running, reason: nil, exit: nil)
    }

    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        if closed { await withCheckedContinuation { waiting.append($0) } }
        return status(executionID, kind: kind, digest: requestDigest, state: .running, reason: nil, exit: nil)
    }

    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        status(executionID, kind: kind, digest: requestDigest, state: .completed,
               reason: .signaled, exit: nil, signal: 15)
    }
}

@Test func primaryMonitorPollAdmitsExecAndStop() async throws {
    let worker = GatedQueryExecutions()
    let fixture = try await ExecutionFixture.make(mode: .service, executions: worker, installPrimary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let run = try await fixture.store.run(id: fixture.handle.runID)
    #expect(try await fixture.store.vm(id: run.vmID).observedState == .running)

    // Hold the monitor's next poll open.
    await worker.close()
    let deadline = Date().addingTimeInterval(5)
    while await worker.inFlight() == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await worker.inFlight() == 1)

    // An exec-style reader is admitted while the poll runs.
    let admitted = try await fixture.manager.withReadyWorker(vmID: run.vmID, runID: run.id) { _, _, _ in "admitted" }
    #expect(admitted == "admitted")
    // A stop waits for the poll (bounded by the reader drain) and proceeds.
    let stopped = try await fixture.manager.stop(ManagerStopRequest(
        vmID: run.vmID, runID: run.id, operationID: "stop-w10d-\(run.id)"))
    #expect(stopped.observedState == .stopped)
    await worker.open()
}

@Test func primaryMonitorStillActsWhenThePrimaryEndsLater() async throws {
    for (query, expected) in [(WorkerExecutionState.completed, VMObservedState.stopped),
                              (WorkerExecutionState.failed, VMObservedState.failed)] {
        let worker = TestExecutions(initial: .running, reason: nil, exit: nil, query: query)
        let fixture = try await ExecutionFixture.make(mode: .service, executions: worker, installPrimary: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
        let deadline = Date().addingTimeInterval(5)
        var state = try await fixture.store.vm(id: vmID).observedState
        while state == .running || state == .stopping, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
            state = try await fixture.store.vm(id: vmID).observedState
        }
        #expect(state == expected, "query \(query) -> \(state)")
    }
}

// MARK: W10B: a failed start says why

/// A primary the guest refuses with errno 2.
private actor ErrnoStartExecutions: WorkerExecutionCommunicating {
    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        WorkerExecutionStatus(
            executionId: executionID, requestDigest: try spec.digest(), kind: kind, state: .failed,
            reason: .startFailed, exitCode: nil, signal: nil, observedAt: observed,
            lastJournalSequence: 2, startErrno: 2)
    }
    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        WorkerExecutionStatus(
            executionId: executionID, requestDigest: requestDigest, kind: kind, state: .failed,
            reason: .startFailed, exitCode: nil, signal: nil, observedAt: observed, lastJournalSequence: 2)
    }
    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus { try await query(handle, executionID: executionID, kind: kind, requestDigest: requestDigest) }
}

private func failureReason(_ fixture: ExecutionFixture) async throws -> (String?, OperationFailureSnapshot?) {
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let operation = try await fixture.store.operation(id: run.id.replacingOccurrences(of: "run-", with: "start-"))
    #expect(operation.errorCode == "EXEC_START_FAILED")
    let reason = operation.resultJSON.flatMap {
        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["reason"] as? String
    return (reason, try await fixture.store.latestFailure(vmID: run.vmID))
}

@Test func failedStartsSayWhy() async throws {
    // The image's user is a name, and the image has no passwd.
    let unresolved = try await ExecutionFixture.make(
        mode: .service, executions: TestExecutions(initial: .running, reason: nil, exit: nil),
        installPrimary: true, imageUser: "missing")
    defer { try? FileManager.default.removeItem(at: unresolved.root) }
    let (reason, failure) = try await failureReason(unresolved)
    let expected = ProcessResolver.explain(.namedUserUnavailable, user: "missing")
    #expect(reason == expected && expected.contains("\"missing\""))
    #expect(failure?.code == "EXEC_START_FAILED" && failure?.reason == expected)

    // The guest refuses the process with errno 2.
    let refused = try await ExecutionFixture.make(
        mode: .service, executions: ErrnoStartExecutions(), installPrimary: true)
    defer { try? FileManager.default.removeItem(at: refused.root) }
    let (guestReason, _) = try await failureReason(refused)
    #expect(guestReason == GuestStartFailure.explain(errno: 2))
    #expect(guestReason?.contains("no such file or directory (errno 2)") == true)

    // Without a reason (no coordinator), the operation result stays empty.
    #expect(GuestStartFailure.explain(errno: nil) == "the guest could not start the process")
    #expect(GuestStartFailure.explain(errno: 99).hasSuffix("error (errno 99)"))
}

@Test func execNamesAnUnresolvedUser() async throws {
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: TestExecutions())
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let users = try GuestPasswdDatabase(data: Data("root:x:0:0::/root:/bin/sh\n".utf8))
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration(), users: users)),
        worker: TestExecutions())
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    await #expect(throws: ExecutionServiceError.invalidRequest(ProcessResolver.explain(.invalidUser, user: "ghost"))) {
        try await service.create(
            vmID: vmID, input: AdditionalExecutionInput(
                runID: fixture.handle.runID, arguments: ["/bin/true"], user: "ghost"),
            idempotencyKey: nil)
    }
}

/// The worker's journal recorded the start failure before any poll: the
/// coordinator still asks the worker once for the errno.
private actor JournaledErrnoExecutions: WorkerExecutionCommunicating {
    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        WorkerExecutionStatus(
            executionId: executionID, requestDigest: try spec.digest(), kind: kind, state: .running,
            reason: nil, exitCode: nil, signal: nil, observedAt: observed, lastJournalSequence: 1)
    }
    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        WorkerExecutionStatus(
            executionId: executionID, requestDigest: requestDigest, kind: kind, state: .failed,
            reason: .startFailed, exitCode: nil, signal: nil, observedAt: observed,
            lastJournalSequence: 2, startErrno: 13)
    }
    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus { try await query(handle, executionID: executionID, kind: kind, requestDigest: requestDigest) }
}

@Test func aJournaledStartFailureStillGetsTheErrno() async throws {
    let worker = JournaledErrnoExecutions()
    // No manager monitor: this coordinator is driven directly.
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let vm = try await fixture.store.vm(id: run.vmID)
    let coordinator = PrimaryExecutionCoordinator(
        store: fixture.store,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration(entrypoint: ["/bin/app"]))),
        worker: worker)
    #expect(try await coordinator.startPrimary(
        vm: vm, run: run, spec: try await fixture.store.currentSpec(vmID: vm.id), handle: fixture.handle) == .running)
    // The journal's result reaches the store first (no errno in it).
    let execution = try #require(try await fixture.store.primaryExecution(runID: run.id))
    let digest = try await fixture.store.executionIntent(id: execution.id).requestDigest
    _ = try await ExecutionService.persist(
        WorkerExecutionStatus(
            executionId: execution.id, requestDigest: digest, kind: .primary, state: .failed,
            reason: .startFailed, exitCode: nil, signal: nil, observedAt: observed, lastJournalSequence: 2),
        store: fixture.store, now: Date(), keyed: false)
    #expect(try await coordinator.queryPrimary(vm: vm, run: run, handle: fixture.handle) == .definitelyNotStarted)
    #expect(await coordinator.startFailureReason(runID: run.id) == GuestStartFailure.explain(errno: 13))
}

// MARK: C14: an execution accepted but never delivered

/// A worker that never received anything: a start is lost on the way, a
/// query fails, and cancel and abandon answer with the fence.
private actor UndeliveredExecutions: WorkerExecutionCommunicating {
    private(set) var cancels = 0
    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus { throw TestExecutionError.receiptLost }
    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus { throw TestExecutionError.receiptLost }
    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        cancels += 1
        return status(executionID, kind: kind, digest: requestDigest, state: .failed,
                      reason: .cancelled, exit: nil)
    }
}

/// Records whether a start found its execution marked as being sent.
private actor DispatchProbeExecutions: WorkerExecutionCommunicating {
    let dispatches: ExecutionDispatches
    private(set) var sentWhileMarked: [Bool] = []
    init(_ dispatches: ExecutionDispatches) { self.dispatches = dispatches }
    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        sentWhileMarked.append(dispatches.contains(executionID))
        return status(executionID, kind: kind, digest: try spec.digest(), state: .running,
                      reason: nil, exit: nil)
    }
    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        status(executionID, kind: kind, digest: requestDigest, state: .running, reason: nil, exit: nil)
    }
}

@Test func anExecutionIsMarkedAsBeingSentOnlyWhileItIsSent() async throws {
    let dispatches = ExecutionDispatches()
    let worker = DispatchProbeExecutions(dispatches)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker, dispatches: dispatches)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let receipt = try await service.create(
        vmID: vmID, input: AdditionalExecutionInput(runID: fixture.handle.runID, arguments: ["/bin/true"]),
        idempotencyKey: nil)
    #expect(await worker.sentWhileMarked == [true])
    #expect(!dispatches.contains(receipt.executionId))
}

@Test func aDeadlineOnAnExecutionNeverDeliveredEndsItWithoutStoppingTheVM() async throws {
    let worker = UndeliveredExecutions()
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    let clock = TestExecutionClock(base)
    let dispatches = ExecutionDispatches()
    let enforcer = ExecutionEnforcer(
        store: fixture.store, lifecycle: fixture.manager, worker: worker, time: clock,
        dispatches: dispatches)
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker, enforcer: enforcer, dispatches: dispatches)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let execution = try await service.create(
        vmID: vmID, input: AdditionalExecutionInput(
            runID: fixture.handle.runID, arguments: ["sleep", "100"], timeoutSeconds: 60),
        idempotencyKey: nil, now: base)
    #expect(execution.state == "pending")
    await clock.set(base.addingTimeInterval(61))
    try await enforcer.notifyResumeOrWallClockChange()
    for _ in 0..<200 {
        if try await service.get(id: execution.executionId).state == "failed" { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let result = try await service.get(id: execution.executionId)
    #expect(result.state == "failed" && result.reason == "timed_out")
    #expect(!result.vmStoppedForEnforcement)
    #expect(try await fixture.store.vm(id: vmID).observedState == .running)
    #expect(await worker.cancels == 1)
}

@Test func anEnforcementWaitsForTheStartItWouldOvertake() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    let clock = TestExecutionClock(base)
    let dispatches = ExecutionDispatches()
    let enforcer = ExecutionEnforcer(
        store: fixture.store, lifecycle: fixture.manager, worker: worker, time: clock,
        dispatches: dispatches)
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker, enforcer: enforcer, dispatches: dispatches)
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    let execution = try await service.create(
        vmID: vmID, input: AdditionalExecutionInput(
            runID: fixture.handle.runID, arguments: ["sleep", "100"], timeoutSeconds: 60),
        idempotencyKey: nil, now: base)
    // As if its start were still on its way.
    dispatches.begin(execution.executionId)
    await clock.set(base.addingTimeInterval(61))
    try await enforcer.notifyResumeOrWallClockChange()
    try await Task.sleep(for: .milliseconds(300))
    #expect(await worker.cancellationCount() == 0)
    #expect(try await service.get(id: execution.executionId).state == "running")
    dispatches.end(execution.executionId)
    for _ in 0..<200 {
        if try await service.get(id: execution.executionId).state == "failed" { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(try await service.get(id: execution.executionId).reason == "timed_out")
    #expect(await worker.cancellationCount() == 1)
}

/// A job's VM starting, with its primary accepted (CANONICAL) and not yet sent.
private func pendingPrimary(
    canonical: Data, digest: String
) async throws -> (URL, StateStore, JobIdentity, RunSnapshot, ManagedWorkerHandle) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c14-primary-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let identity = acceptedJobIdentity()
    let normalized = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"resend","mode":"job","profile":"lean",
    "image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
    "process":{"entrypoint":["/bin/app"]}}
    """.utf8)).canonicalData
    _ = try await store.acceptJob(JobAcceptance(
        identity: identity, canonicalSpec: normalized, requestDigest: "resend-digest",
        resultJSON: Data("{}".utf8), createdAt: observed))
    _ = try await store.createVM(VMCreation(
        id: identity.vmID, name: "resend", mode: .job, cleanupPolicy: .remove,
        normalizedSpec: normalized, imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: identity.createOperationID, createdAt: observed))
    _ = try await store.completeCreation(
        vmID: identity.vmID, operationID: identity.createOperationID, completedAt: observed)
    let workerID = UUID().uuidString.lowercased()
    let run = try await store.beginRun(RunCreation(
        id: identity.runID, vmID: identity.vmID, operationID: identity.startOperationID,
        ownerInstanceID: workerID, createdAt: observed, leases: [], reservations: []))
    _ = try await store.beginExecution(ExecutionAcceptance(
        id: identity.executionID, vmID: identity.vmID, runID: identity.runID,
        operationID: identity.executionOperationID, kind: .primary,
        canonicalRequest: canonical, requestDigest: digest,
        createdAt: observed, readyGuestChannel: true))
    let handle = ManagedWorkerHandle(
        runID: identity.runID, workerInstanceID: workerID, pid: 101,
        processStartIdentity: "101:1", controlSocket: root.appendingPathComponent("control.sock"),
        journal: root.appendingPathComponent("journal.jsonl"),
        reconnectSecret: Data(repeating: 7, count: 32))
    return (root, store, identity, run, handle)
}

@Test func aPrimaryAcceptedButNeverSentIsSentAgain() async throws {
    // Accepted, and the manager stopped before sending it.
    let spec = WorkerExecutionSpec(argv: ["/bin/app"], environment: ["IMAGE": "yes"], cwd: "/work")
    let (root, store, identity, run, handle) = try await pendingPrimary(
        canonical: try spec.canonicalData(), digest: try spec.digest())
    defer { try? FileManager.default.removeItem(at: root) }
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let coordinator = PrimaryExecutionCoordinator(
        store: store,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker)
    let vm = try await store.vm(id: identity.vmID)
    #expect(try await coordinator.queryPrimary(vm: vm, run: run, handle: handle) == .running)
    // Sent with the accepted request: its digest matched, so the store took the answer.
    #expect(await worker.counts() == (1, 0))
    #expect(try await store.execution(id: identity.executionID).state == .running)
    // Once it runs, it is only queried.
    #expect(try await coordinator.queryPrimary(vm: vm, run: run, handle: handle) == .running)
    #expect(await worker.counts() == (1, 1))
}

@Test func aPrimaryWhoseRequestCantBeReadIsQueried() async throws {
    // Valid JSON, but not a request this version can send again.
    let canonical = Data("{\"argv\":\"not-a-list\"}".utf8)
    let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    let (root, store, identity, run, handle) = try await pendingPrimary(canonical: canonical, digest: digest)
    defer { try? FileManager.default.removeItem(at: root) }
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let coordinator = PrimaryExecutionCoordinator(
        store: store,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker)
    let vm = try await store.vm(id: identity.vmID)
    #expect(try await coordinator.queryPrimary(vm: vm, run: run, handle: handle) == .running)
    #expect(await worker.counts() == (0, 1))
}

// MARK: S04A2A: a keyed retry with the VM's worker gone

@Test func aKeyedRetryAfterTheWorkerIsGoneGetsItsReceipt() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker)
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let input = AdditionalExecutionInput(runID: run.id, arguments: ["sleep", "100"])
    let first = try await service.create(vmID: run.vmID, input: input, idempotencyKey: "kept")
    // The run ends: no ready worker answers for the VM any more.
    _ = try await fixture.manager.stop(ManagerStopRequest(
        vmID: run.vmID, runID: run.id, operationID: "stop-kept"))
    let retry = try await service.create(vmID: run.vmID, input: input, idempotencyKey: "kept")
    #expect(retry.replayed && retry.executionId == first.executionId)
    #expect(retry.operationId == first.operationId)
    #expect(await worker.counts().0 == 1, "nothing was sent again")
    // A new key is never accepted without a worker, and a request that
    // doesn't match the key's is never answered with its receipt (an ended
    // run's broker environment is gone, so it keeps the unavailable error).
    await #expect(throws: ExecutionServiceError.guestUnavailable) {
        try await service.create(vmID: run.vmID, input: input, idempotencyKey: "new")
    }
    await #expect(throws: ExecutionServiceError.guestUnavailable) {
        try await service.create(
            vmID: run.vmID, input: AdditionalExecutionInput(runID: run.id, arguments: ["/bin/true"]),
            idempotencyKey: "kept")
    }
}

private struct ImageMetadataUnreadable: Error {}

private struct UnreadableImageMetadata: ImageProcessMetadataProviding {
    func metadata(for spec: KoalaVMSpec) async throws -> ImageProcessMetadata {
        throw ImageMetadataUnreadable()
    }
}

private final class ReportLines: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ line: String) { lock.lock(); values.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return values }
}

@Test func anErrorTheAPICallsResourceExhaustedIsReportedWithItsCause() async throws {
    let worker = TestExecutions()
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let reports = ReportLines()
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: UnreadableImageMetadata(), worker: worker,
        report: { reports.append($0) })
    let vmID = (try await fixture.store.run(id: fixture.handle.runID)).vmID
    await #expect(throws: ExecutionServiceError.resourceExhausted) {
        try await service.create(
            vmID: vmID,
            input: AdditionalExecutionInput(runID: fixture.handle.runID, arguments: ["/bin/true"]),
            idempotencyKey: nil)
    }
    #expect(reports.lines.count == 1)
    #expect(reports.lines.first?.hasPrefix("an execution in VM \(vmID) failed with RESOURCE_EXHAUSTED: ") == true)
    #expect(reports.lines.first?.contains("ImageMetadataUnreadable") == true)
    #expect(await worker.counts().0 == 0)
    // A named error is the API's own answer and isn't reported.
    await #expect(throws: ExecutionServiceError.notFound) {
        try await service.get(id: "99999999-9999-4999-8999-999999999999")
    }
    #expect(reports.lines.count == 1)
}

@Test func anUnavailableGuestIsReportedWithItsCause() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let reports = ReportLines()
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker, report: { reports.append($0) })
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let input = AdditionalExecutionInput(runID: run.id, arguments: ["sleep", "100"])
    let first = try await service.create(vmID: run.vmID, input: input, idempotencyKey: "kept")
    _ = try await fixture.manager.stop(ManagerStopRequest(
        vmID: run.vmID, runID: run.id, operationID: "stop-c42"))
    // A keyed retry answered with its receipt isn't an error, so it isn't reported.
    let retry = try await service.create(vmID: run.vmID, input: input, idempotencyKey: "kept")
    #expect(retry.executionId == first.executionId)
    #expect(reports.lines.isEmpty)
    await #expect(throws: ExecutionServiceError.guestUnavailable) {
        try await service.create(vmID: run.vmID, input: input, idempotencyKey: nil)
    }
    #expect(reports.lines == [
        "an execution in VM \(run.vmID) failed with GUEST_UNAVAILABLE: "
            + "invalid worker identity: run is not current and available",
    ])
    #expect(await worker.counts().0 == 1, "nothing was sent to the worker")
}

/// C45 (#441): a start whose receipt is lost is left for reconciliation, and
/// the log says why (the CLI only sees the outcome, about 30 s later).
@Test func aStartWithoutAReceiptIsReportedWithItsCause() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil, loseStartReceipt: true)
    let fixture = try await ExecutionFixture.make(mode: .environment, executions: worker)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let reports = ReportLines()
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker, report: { reports.append($0) })
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let receipt = try await service.create(
        vmID: run.vmID, input: AdditionalExecutionInput(runID: run.id, arguments: ["true"]),
        idempotencyKey: nil)
    #expect(receipt.state == "pending")
    #expect(reports.lines == [
        "execution \(receipt.executionId) in VM \(run.vmID): no receipt from the worker "
            + "(\(TestExecutionError.receiptLost)); left for reconciliation",
    ])
}

// MARK: C46 (#451): a run whose journal can't be read

/// The worker claims a record past those it started with, and the journal
/// can't be read from then on (C43 on APFS, #437: `invalid record`).
private final class BrokenJournal: WorkerJournalReading, WorkerControlCommunicating, @unchecked Sendable {
    private let lock = NSLock()
    private var broken = false
    func breakIt() { lock.withLock { broken = true } }
    private var highWater: UInt64 { lock.withLock { broken ? 3 : 2 } }

    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput] {
        if lock.withLock({ broken }) { throw ManagerError.journal("invalid record") }
        return try TestJournal().events(from: handle, after: sequence, through: highWater)
    }
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        response(handle, .ready)
    }
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        response(handle, .stopped)
    }
    private func response(
        _ handle: ManagedWorkerHandle, _ phase: WorkerControlPhase
    ) -> WorkerControlResponse {
        WorkerControlResponse(
            runId: handle.runID, workerInstanceId: handle.workerInstanceID,
            nonce: String(repeating: "a", count: 64), proof: String(repeating: "b", count: 64),
            phase: phase, lastJournalSequence: highWater, helperStatus: .ready)
    }
}

@Test func anExecRefusedForAnUnreadableJournalSaysSoAndIsntRetryable() async throws {
    let worker = TestExecutions(initial: .running, reason: nil, exit: nil)
    let broken = BrokenJournal()
    let fixture = try await ExecutionFixture.make(
        mode: .environment, executions: worker, control: broken, journal: broken)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let reports = ReportLines()
    let service = ExecutionService(
        store: fixture.store, lifecycle: fixture.manager,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(process: OCIProcessConfiguration())),
        worker: worker, report: { reports.append($0) })
    let router = APIRouter(routes: ExecutionRoutes.make(service: service))
    let run = try await fixture.store.run(id: fixture.handle.runID)
    let body = Data("{\"runId\":\"\(run.id)\",\"arguments\":[\"sleep\",\"100\"]}".utf8)
    let request = APIRequest(
        method: "POST", path: "/v1/vms/\(run.vmID)/executions",
        headers: ["content-type": "application/json"], body: body)
    let inFlight = await router.route(request)
    #expect(inFlight.status == 202)
    let receipt = try JSONDecoder().decode(ExecutionReceipt.self, from: inFlight.body)
    broken.breakIt()

    let refused = await router.route(request)
    #expect(refused.status == 409)
    let json = try #require(JSONSerialization.jsonObject(with: refused.body) as? [String: Any])
    let error = try #require(json["error"] as? [String: Any])
    #expect(error["code"] as? String == "GUEST_UNAVAILABLE")
    #expect(error["retryable"] as? Bool == false)
    #expect(error["message"] as? String
        == "The VM's run journal can't be read, so no execution can be recorded; "
            + "nothing was run. Stop and start the VM.")
    #expect(reports.lines == [
        "an execution in VM \(run.vmID) failed with GUEST_UNAVAILABLE: "
            + "worker journal failed: invalid record",
    ])
    #expect(await worker.counts().0 == 1, "nothing more was sent to the worker")

    // C49 (#452): following the exec already running is refused the same
    // way, and not as retryable, so the CLI stops at once instead of
    // reattaching for 60 s.
    let attach = await service.attach(APIRequest(
        method: "GET", path: "/v1/executions/\(receipt.executionId)/attach",
        query: ["runId": run.id, "write": "false"]))
    guard case .rejected(let attachRefusal) = attach else {
        Issue.record("attach was accepted with an unreadable journal"); return
    }
    #expect(attachRefusal.status == 409)
    let attachJSON = try #require(JSONSerialization.jsonObject(with: attachRefusal.body) as? [String: Any])
    let attachError = try #require(attachJSON["error"] as? [String: Any])
    #expect(attachError["code"] as? String == "STREAM_UNAVAILABLE")
    #expect(attachError["retryable"] as? Bool == false)
    #expect(attachError["message"] as? String
        == "The VM's run journal can't be read, so this execution can't be followed. "
            + "Stop and start the VM; the execution then ends lost.")

    // The fix it names works: the stop is confirmed, and the execution that
    // was in flight ends lost instead of staying running (#422).
    let stopped = try await fixture.manager.stop(ManagerStopRequest(
        vmID: run.vmID, runID: run.id, operationID: "stop-c46"))
    #expect(stopped.observedState == .stopped)
    let lost = try await fixture.store.execution(id: receipt.executionId)
    #expect(lost.state == .failed && lost.reason == .lost)
}
