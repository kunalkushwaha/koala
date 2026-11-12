import KoalaSystem
import Crypto
import Foundation
import SQLite3
import KoalaCore
import KoalaResources
import KoalaWorker
import Testing
@testable import KoalaManager

private let fixedTime = "2026-10-03T02:00:00Z"

private func temporaryRoot(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c09b-\(label)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct FixedSampler: HostResourceSampling {
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 10_000,
            availableMemoryBytes: 9_000, memoryPressure: pressure,
            filesystemCapacityBytes: 10_000,
            filesystemAvailableBytes: 9_000, filesystemDevice: 7)
    }
}

private func testBudget() -> ResourceBudget {
    ResourceBudget(
        minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
        minimumDiskReserveBytes: 0, diskReservePercent: 0,
        leanOverheadBytes: 100, fullOverheadBytes: 200,
        jobGrowthBytes: 10, persistentGrowthBytes: 20,
        maximumConcurrentStarts: 4, maximumConcurrentPreparations: 2,
        sampleMaximumAgeSeconds: 5, pressureStopConcurrency: 2,
        pressureStopDeadlineSeconds: 1)
}

private actor FakeRuntime: WorkerRuntimeManaging {
    var handle: ManagedWorkerHandle
    var lookup: WorkerLookupResult
    var launchFailure: WorkerLaunchFailure?
    private(set) var launchCount = 0
    private(set) var locateCount = 0

    init(handle: ManagedWorkerHandle) {
        self.handle = handle; self.lookup = .found(handle)
    }

    private(set) var launchedSecrets: [(GuestSecretReference, [UInt8])]?
    private(set) var launchedNetworkDigest: String?
    var onLaunch: (@Sendable () async -> Void)?
    func setOnLaunch(_ value: @escaping @Sendable () async -> Void) { onLaunch = value }

    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        launchCount += 1
        launchedNetworkDigest = request.network?.policyDigest
        await onLaunch?()
        launchedSecrets = request.secrets.map { material in
            material.references.indices.map { index in
                (material.references[index], material.withValue(at: index) { [UInt8]($0) })
            }
        }
        if let launchFailure { throw launchFailure }
        return handle
    }

    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        locateCount += 1
        return lookup
    }

    func setLookup(_ value: WorkerLookupResult) { lookup = value }
    func setLaunchFailure(_ value: WorkerLaunchFailure?) { launchFailure = value }

    private(set) var releasedScratch: [String] = []
    private(set) var reconciledKeeping: [Set<String>] = []
    func releaseRunScratch(runID: String) async { releasedScratch.append(runID) }
    func reconcileScratch(keeping runIDs: Set<String>) async { reconciledKeeping.append(runIDs) }

    /// C18: the run directories present, and those removed.
    var directories: [String] = []
    private(set) var removedDirectories: [String] = []
    func setDirectories(_ value: [String]) { directories = value }
    func removeRunDirectory(runID: String) async -> Bool {
        removedDirectories.append(runID); directories.removeAll { $0 == runID }; return true
    }
    func runDirectories() async -> [String] { directories }

    /// S04A2A: where the ended run's journal is (the fake journal ignores it).
    var journalURL: URL?
    func setJournalURL(_ value: URL?) { journalURL = value }
    func journalLocation(runID: String) async -> URL? { journalURL }
}

private actor FakeControl: WorkerControlCommunicating {
    var statusResponse: WorkerControlResponse
    var stopResponse: WorkerControlResponse
    var statusDelayNanoseconds: UInt64 = 0

    init(status: WorkerControlResponse, stop: WorkerControlResponse) {
        statusResponse = status; stopResponse = stop
    }

    /// Responses returned, in order, before `statusResponse`.
    var statusSequence: [WorkerControlResponse] = []

    /// S04A2A: the worker is gone; its control socket refuses.
    var statusError: (any Error)?
    func setStatusError(_ value: (any Error)?) { statusError = value }

    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        if let statusError { throw statusError }
        if statusDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: statusDelayNanoseconds)
        }
        if !statusSequence.isEmpty { return statusSequence.removeFirst() }
        return statusResponse
    }

    func setStatusSequence(_ value: [WorkerControlResponse]) { statusSequence = value }

    /// S04A2A: the worker died while it stopped; the stop's answer is lost.
    var stopError: (any Error)?
    func setStopError(_ value: (any Error)?) { stopError = value }

    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        if let stopError { throw stopError }
        return stopResponse
    }

    func setStatus(_ response: WorkerControlResponse) { statusResponse = response }
    func setStop(_ response: WorkerControlResponse) { stopResponse = response }
    func setStatusDelay(_ value: UInt64) { statusDelayNanoseconds = value }

    /// C09F1: packet endpoints handed over; refused unless enabled.
    private(set) var reattached = 0
    var reattachSucceeds = false
    func setReattachSucceeds(_ value: Bool) { reattachSucceeds = value }
    func reattachNetwork(_ handle: ManagedWorkerHandle, packet: Int32) async throws -> WorkerControlResponse {
        guard reattachSucceeds, fcntl(packet, F_GETFD) >= 0 else { throw ManagerError.control("refused") }
        reattached += 1
        return statusResponse
    }
}

private actor MultiRuntime: WorkerRuntimeManaging {
    let handles: [String: ManagedWorkerHandle]
    init(_ handles: [String: ManagedWorkerHandle]) { self.handles = handles }
    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        guard let handle = handles[request.run.id] else {
            throw WorkerLaunchFailure.definitelyNotStarted("missing test handle")
        }
        return handle
    }
    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        handles[recovery.run.id].map(WorkerLookupResult.found)
            ?? .confirmedAbsent(evidence: Data("{\"test\":\"absent\"}".utf8))
    }
}

private actor BlockingControl: WorkerControlCommunicating {
    private let blockedRun: String
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(blockedRun: String) { self.blockedRun = blockedRun }

    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        if handle.runID == blockedRun {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }
        return response(
            run: handle.runID, worker: handle.workerInstanceID,
            phase: .ready, highWater: 2)
    }

    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        response(
            run: handle.runID, worker: handle.workerInstanceID,
            phase: .stopped, highWater: 2)
    }

    func hasEntered() -> Bool { entered }
    func release() { continuation?.resume(); continuation = nil }
}

private struct MisclassifiedControl: WorkerControlCommunicating {
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        throw WorkerLaunchFailure.definitelyNotStarted("post-launch control error")
    }
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        throw WorkerLaunchFailure.definitelyNotStarted("post-launch control error")
    }
}

/// C52: how many reads to answer as released past their boundary.
private final class ReleasedReads: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 0
    private(set) var reads = 0
    func set(_ count: Int) { lock.withLock { remaining = count; reads = 0 } }
    func take() -> Bool {
        lock.withLock {
            reads += 1
            guard remaining > 0 else { return false }
            remaining -= 1; return true
        }
    }
}

private struct FakeJournal: WorkerJournalReading {
    let records: [WorkerEventInput]
    /// S04A2A: what an ended worker's journal holds past the last answer.
    var afterEnd: [WorkerEventInput] = []
    var released = ReleasedReads()
    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput] {
        if released.take() {
            throw ManagerError.journalReleased("journal released past the ingested records")
        }
        return records.filter { $0.sequence > sequence && $0.sequence <= highWater }
    }
    func eventsAfterEnd(
        journal: URL, runID: String, workerInstanceID: String, after sequence: Int64
    ) throws -> [WorkerEventInput] {
        (records + afterEnd).filter { $0.sequence > sequence }
    }
}

private func response(
    run: String, worker: String, phase: WorkerControlPhase, highWater: UInt64
) -> WorkerControlResponse {
    WorkerControlResponse(
        runId: run, workerInstanceId: worker,
        nonce: String(repeating: "a", count: 64), proof: String(repeating: "b", count: 64),
        phase: phase, lastJournalSequence: highWater, helperStatus: .absent)
}

private func records(_ kinds: [String], metadata: [String: String] = [:]) -> [WorkerEventInput] {
    kinds.enumerated().map { index, kind in
        WorkerEventInput(
            sequence: Int64(index + 1), type: kind,
            metadata: Data((metadata[kind] ?? "{}").utf8), receivedAt: fixedTime)
    }
}

private func createVM(
    store: StateStore, id: String, mode: VMMode = .environment
) async throws {
    let operation = "create-\(id)"
    _ = try await store.createVM(VMCreation(
        id: id, name: id, mode: mode,
        cleanupPolicy: mode == .job ? .remove : .retain,
        normalizedSpec: Data("{\"id\":\"\(id)\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: operation, createdAt: fixedTime))
    _ = try await store.completeCreation(
        vmID: id, operationID: operation, completedAt: fixedTime)
}

private func runRequest(_ id: String) -> RunCreation {
    RunCreation(
        id: "run-\(id)", vmID: id, operationID: "start-\(id)",
        ownerInstanceID: "worker-\(id)", createdAt: fixedTime,
        leases: [], reservations: [
            RunReservation(id: "guest-\(id)", kind: .guestMemory, bytes: 100),
            RunReservation(id: "overhead-\(id)", kind: .hostOverhead, bytes: 100),
            RunReservation(id: "growth-\(id)", kind: .diskGrowth, bytes: 10),
        ])
}

private struct Context {
    let root: URL
    let store: StateStore
    let manager: LifecycleManager
    let runtime: FakeRuntime
    let control: FakeControl
    let handle: ManagedWorkerHandle
}

private func context(
    _ id: String, status: WorkerControlPhase = .ready,
    statusHighWater: UInt64 = 2, journalKinds: [String] = ["starting", "ready"],
    network: (any RunNetworkSessions)? = nil, afterEnd: [WorkerEventInput] = [],
    journalMetadata: [String: String] = [:], journalRecords: [WorkerEventInput]? = nil,
    released: ReleasedReads = ReleasedReads()
) async throws -> Context {
    let root = try temporaryRoot(id)
    let store = try StateStore(root: root)
    try await createVM(store: store, id: id)
    let handle = ManagedWorkerHandle(
        runID: "run-\(id)", workerInstanceID: "worker-\(id)", pid: 4321,
        processStartIdentity: "4321:1", controlSocket: root.appendingPathComponent("worker.sock"),
        journal: root.appendingPathComponent("journal.jsonl"), reconnectSecret: Data(repeating: 7, count: 32))
    let runtime = FakeRuntime(handle: handle)
    let control = FakeControl(
        status: response(run: handle.runID, worker: handle.workerInstanceID,
                         phase: status, highWater: statusHighWater),
        stop: response(run: handle.runID, worker: handle.workerInstanceID,
                       phase: .stopped, highWater: UInt64(journalKinds.count)))
    let admission = try ResourceAdmissionController(
        store: store, root: root, sampler: FixedSampler(), budget: testBudget())
    let manager = LifecycleManager(
        store: store, admission: admission, runtime: runtime, control: control,
        journal: FakeJournal(
            records: journalRecords ?? records(journalKinds, metadata: journalMetadata), afterEnd: afterEnd,
            released: released),
        configuration: ManagerConfiguration(readinessAttempts: 2, readinessPollNanoseconds: 1),
        network: network)
    return Context(
        root: root, store: store, manager: manager, runtime: runtime,
        control: control, handle: handle)
}

@Test func admittedStartBindsIdentityIngestsJournalAndRuns() async throws {
    let value = try await context("success")
    defer { try? FileManager.default.removeItem(at: value.root) }
    let vm = try await value.manager.start(ManagerStartRequest(
        run: runRequest("success"), expectedFilesystemDevice: 7))
    #expect(vm.observedState == .running)
    let run = try await value.store.run(id: "run-success")
    #expect(run.ownerPID == 4321)
    #expect(run.ownerStartIdentity == "4321:1")
    #expect(run.lastIngestedSequence == 2)
    #expect(try await value.store.operation(id: "start-success").state == .succeeded)
}

@Test func definiteAndUnknownLaunchFailuresHaveDifferentOwnership() async throws {
    let definite = try await context("definite", statusHighWater: 0, journalKinds: [])
    defer { try? FileManager.default.removeItem(at: definite.root) }
    await definite.runtime.setLaunchFailure(.definitelyNotStarted("spawn rejected"))
    let failed = try await definite.manager.start(ManagerStartRequest(
        run: runRequest("definite"), expectedFilesystemDevice: 7))
    #expect(failed.observedState == .failed)
    #expect(try await definite.store.run(id: "run-definite").liveReservationBytes == 0)

    let unknown = try await context("unknown", statusHighWater: 0, journalKinds: [])
    defer { try? FileManager.default.removeItem(at: unknown.root) }
    await unknown.runtime.setLaunchFailure(.outcomeUnknown("spawn acknowledgement lost"))
    let uncertain = try await unknown.manager.start(ManagerStartRequest(
        run: runRequest("unknown"), expectedFilesystemDevice: 7))
    #expect(uncertain.observedState == .terminationUnknown)
    #expect(try await unknown.store.run(id: "run-unknown").liveReservationBytes == 210)
}

@Test func postLaunchErrorsCannotClaimWorkerWasAbsent() async throws {
    let root = try temporaryRoot("post-launch")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    try await createVM(store: store, id: "post-launch")
    let handle = ManagedWorkerHandle(
        runID: "run-post-launch", workerInstanceID: "worker-post-launch", pid: 55,
        processStartIdentity: "55:1", controlSocket: root.appendingPathComponent("sock"),
        journal: root.appendingPathComponent("journal"),
        reconnectSecret: Data(repeating: 5, count: 32))
    let runtime = FakeRuntime(handle: handle)
    let admission = try ResourceAdmissionController(
        store: store, root: root, sampler: FixedSampler(), budget: testBudget())
    let manager = LifecycleManager(
        store: store, admission: admission, runtime: runtime,
        control: MisclassifiedControl(), journal: FakeJournal(records: []))
    let vm = try await manager.start(ManagerStartRequest(
        run: runRequest("post-launch"), expectedFilesystemDevice: 7))
    #expect(vm.observedState == .terminationUnknown)
    #expect(try await store.run(id: handle.runID).liveReservationBytes == 210)
}

@Test func recoveryReattachesWithoutLaunchingAndReplayIsIdempotent() async throws {
    let value = try await context("recover")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.store.beginAdmittedRun(RunCreation(
        id: "run-recover", vmID: "recover", operationID: "start-recover",
        ownerInstanceID: "worker-recover", ownerPID: 4321,
        ownerStartIdentity: "4321:1", createdAt: fixedTime,
        leases: [], reservations: runRequest("recover").reservations),
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 10_000, memoryReserveBytes: 0,
            filesystemCapacityBytes: 10_000, filesystemAvailableBytes: 9_000,
            diskReserveBytes: 0))
    let first = await value.manager.recover()
    #expect(first.count == 1)
    #expect(first[0].state == .running)
    let second = await value.manager.recover()
    #expect(second.count == 1)
    #expect(second[0].state == .running)
    #expect(await value.runtime.launchCount == 0)
    #expect(try await value.store.run(id: "run-recover").lastIngestedSequence == 2)
}

@Test func cancellationUsesCancelStartAndSameVMMutationIsSerialized() async throws {
    let value = try await context("cancel")
    defer { try? FileManager.default.removeItem(at: value.root) }
    await value.control.setStatusDelay(2_000_000_000)
    let start = Task {
        try await value.manager.start(ManagerStartRequest(
            run: runRequest("cancel"), expectedFilesystemDevice: 7))
    }
    for _ in 0..<100 {
        if (try? await value.store.vm(id: "cancel").observedState) == .starting { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    await #expect(throws: ManagerError.self) {
        try await value.manager.stop(ManagerStopRequest(
            vmID: "cancel", runID: "run-cancel", operationID: "conflict"))
    }
    start.cancel()
    await #expect(throws: CancellationError.self) { try await start.value }
    #expect(try await value.store.vm(id: "cancel").observedState == .stopped)
    #expect(try await value.store.operation(id: "start-cancel").state == .cancelled)
    let inventory = try await value.store.recoveryInventory()
    #expect(inventory.isEmpty)
}

@Test func recoveryUncertaintyRetainsThenAuthenticatedWorkerReattaches() async throws {
    let value = try await context("reattach")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("reattach"), expectedFilesystemDevice: 7))
    await value.runtime.setLookup(.uncertain("socket unavailable"))
    let uncertain = await value.manager.recover()
    #expect(uncertain[0].state == .terminationUnknown)
    #expect(try await value.store.run(id: "run-reattach").liveReservationBytes == 210)
    await value.runtime.setLookup(.found(value.handle))
    let recovered = await value.manager.recover()
    #expect(recovered[0].state == .running)
    #expect(recovered[0].error == nil)
    #expect(try await value.store.run(id: "run-reattach").liveReservationBytes == 210)
}

@Test func confirmedAbsenceAndPressureStopReleaseOnlyAfterEvidence() async throws {
    let lost = try await context("lost")
    defer { try? FileManager.default.removeItem(at: lost.root) }
    _ = try await lost.manager.start(ManagerStartRequest(
        run: runRequest("lost"), expectedFilesystemDevice: 7))
    await lost.runtime.setLookup(.confirmedAbsent(
        evidence: Data("{\"process\":\"absent\",\"lease\":\"released\"}".utf8)))
    let result = await lost.manager.recover()
    #expect(result[0].state == .failed)
    #expect(try await lost.store.run(id: "run-lost").liveReservationBytes == 0)

    let pressure = try await context("pressure")
    defer { try? FileManager.default.removeItem(at: pressure.root) }
    _ = try await pressure.manager.start(ManagerStartRequest(
        run: runRequest("pressure"), expectedFilesystemDevice: 7))
    let pressureExecutionID = UUID().uuidString.lowercased()
    let pressureExecutionOperationID = UUID().uuidString.lowercased()
    let pressureRequest = Data("{\"argv\":[\"/bin/sleep\",\"300\"]}".utf8)
    let pressureDigest = SHA256.hash(data: pressureRequest)
        .map { String(format: "%02x", $0) }.joined()
    _ = try await pressure.store.beginExecution(ExecutionAcceptance(
        id: pressureExecutionID, vmID: "pressure", runID: "run-pressure",
        operationID: pressureExecutionOperationID, kind: .primary,
        canonicalRequest: pressureRequest, requestDigest: pressureDigest,
        createdAt: fixedTime, readyGuestChannel: true))
    _ = try await pressure.store.markExecutionRunning(
        id: pressureExecutionID, requestDigest: pressureDigest, observedAt: fixedTime)
    let responder = LifecyclePressureResponder()
    responder.install(pressure.manager)
    let live = try #require(await pressure.store.resourceReservations().runs.first)
    let answer = await responder.requestStop(
        run: live,
        reason: .memory, deadline: Date().addingTimeInterval(1))
    #expect(answer == .confirmed)
    #expect(try await pressure.store.vm(id: "pressure").observedState == .stopped)
    #expect(try await pressure.store.run(id: "run-pressure").liveReservationBytes == 0)
    let pressureExecution = try await pressure.store.execution(id: pressureExecutionID)
    #expect(pressureExecution.state == .failed && pressureExecution.reason == .lost)
    #expect(pressureExecution.exitCode == nil && pressureExecution.signal == nil)
}

private func recoverInterruptedJobStop(
    kind: String, workerStopped: Bool
) async throws -> ExecutionSnapshot {
    let name = "interrupted-\(kind)-\(workerStopped ? "stopped" : "absent")"
    let root = try temporaryRoot(name)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    try await createVM(store: store, id: name, mode: .job)
    let handle = ManagedWorkerHandle(
        runID: "run-\(name)", workerInstanceID: "worker-\(name)",
        pid: 4321, processStartIdentity: "4321:1",
        controlSocket: root.appendingPathComponent("worker.sock"),
        journal: root.appendingPathComponent("journal.jsonl"),
        reconnectSecret: Data(repeating: 7, count: 32))
    let runtime = FakeRuntime(handle: handle)
    _ = try await store.beginAdmittedRun(RunCreation(
        id: handle.runID, vmID: name, operationID: "start-\(name)",
        ownerInstanceID: handle.workerInstanceID,
        ownerPID: handle.pid, ownerStartIdentity: handle.processStartIdentity,
        createdAt: fixedTime, leases: [], reservations: runRequest(name).reservations),
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 10_000, memoryReserveBytes: 0,
            filesystemCapacityBytes: 10_000, filesystemAvailableBytes: 9_000,
            diskReserveBytes: 0))
    _ = try await store.markRunReady(
        runID: handle.runID, ownerInstanceID: handle.workerInstanceID,
        completedAt: fixedTime)
    let executionID = UUID().uuidString.lowercased()
    let request = Data("{\"argv\":[\"/bin/sleep\",\"300\"]}".utf8)
    let digest = SHA256.hash(data: request)
        .map { String(format: "%02x", $0) }.joined()
    _ = try await store.beginExecution(ExecutionAcceptance(
        id: executionID, vmID: name, runID: handle.runID,
        operationID: UUID().uuidString.lowercased(), kind: .primary,
        canonicalRequest: request, requestDigest: digest, createdAt: fixedTime,
        readyGuestChannel: true))
    _ = try await store.markExecutionRunning(
        id: executionID, requestDigest: digest, observedAt: fixedTime)
    // The previous manager persisted the stop and exited before confirmation.
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "\(kind)-\(name)", vmID: name, runID: handle.runID, kind: kind,
        createdAt: fixedTime))
    if !workerStopped {
        await runtime.setLookup(.confirmedAbsent(
            evidence: Data("{\"lease\":\"released\",\"process\":\"absent\"}".utf8)))
    }
    let stopped = response(
        run: handle.runID, worker: handle.workerInstanceID, phase: .stopped, highWater: 0)
    let manager = LifecycleManager(
        store: store,
        admission: try ResourceAdmissionController(
            store: store, root: root, sampler: FixedSampler(), budget: testBudget()),
        runtime: runtime, control: FakeControl(status: stopped, stop: stopped),
        journal: FakeJournal(records: []))

    let recovered = await manager.recover()
    #expect(recovered.count == 1 && recovered[0].error == nil)
    #expect(try await store.run(id: handle.runID).terminationConfirmedAt != nil)
    #expect(try await store.operation(id: "\(kind)-\(name)").state == .succeeded)
    return try await store.execution(id: executionID)
}

// C46 (#422): before C46 an ordinary stop left the execution running for
// good; any confirmed termination now ends it lost.
@Test func aRecoveredStopRecordsExecutionLossWhateverItsKind() async throws {
    for workerStopped in [false, true] {
        for kind in ["pressure-stop", "stop"] {
            let execution = try await recoverInterruptedJobStop(
                kind: kind, workerStopped: workerStopped)
            #expect(execution.state == .failed && execution.reason == .lost, "\(kind)")
            #expect(execution.exitCode == nil && execution.signal == nil)
        }
    }
}

@Test func confirmedUnexpectedJobLossAtomicallyRecordsLostBeforeCleanup() async throws {
    let root = try temporaryRoot("job-worker-loss")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    try await createVM(store: store, id: "job-worker-loss", mode: .job)
    let handle = ManagedWorkerHandle(
        runID: "run-job-worker-loss", workerInstanceID: "worker-job-worker-loss",
        pid: 4321, processStartIdentity: "4321:1",
        controlSocket: root.appendingPathComponent("worker.sock"),
        journal: root.appendingPathComponent("journal.jsonl"),
        reconnectSecret: Data(repeating: 7, count: 32))
    let runtime = FakeRuntime(handle: handle)
    _ = try await store.beginAdmittedRun(RunCreation(
        id: handle.runID, vmID: "job-worker-loss",
        operationID: "start-job-worker-loss",
        ownerInstanceID: handle.workerInstanceID,
        ownerPID: handle.pid, ownerStartIdentity: handle.processStartIdentity,
        createdAt: fixedTime, leases: [],
        reservations: runRequest("job-worker-loss").reservations),
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 10_000, memoryReserveBytes: 0,
            filesystemCapacityBytes: 10_000, filesystemAvailableBytes: 9_000,
            diskReserveBytes: 0))
    _ = try await store.markRunReady(
        runID: handle.runID, ownerInstanceID: handle.workerInstanceID,
        completedAt: fixedTime)
    let executionID = UUID().uuidString.lowercased()
    let executionOperationID = UUID().uuidString.lowercased()
    let request = Data("{\"argv\":[\"/bin/sleep\",\"300\"]}".utf8)
    let digest = SHA256.hash(data: request)
        .map { String(format: "%02x", $0) }.joined()
    _ = try await store.beginExecution(ExecutionAcceptance(
        id: executionID, vmID: "job-worker-loss", runID: handle.runID,
        operationID: executionOperationID, kind: .primary,
        canonicalRequest: request, requestDigest: digest, createdAt: fixedTime,
        readyGuestChannel: true))
    _ = try await store.markExecutionRunning(
        id: executionID, requestDigest: digest, observedAt: fixedTime)
    await runtime.setLookup(.confirmedAbsent(
        evidence: Data("{\"lease\":\"released\",\"process\":\"absent\"}".utf8)))
    let admission = try ResourceAdmissionController(
        store: store, root: root, sampler: FixedSampler(), budget: testBudget())
    let manager = LifecycleManager(
        store: store, admission: admission, runtime: runtime,
        control: FakeControl(
            status: response(
                run: handle.runID, worker: handle.workerInstanceID,
                phase: .ready, highWater: 0),
            stop: response(
                run: handle.runID, worker: handle.workerInstanceID,
                phase: .stopped, highWater: 0)),
        journal: FakeJournal(records: []))

    let recovered = await manager.recover()
    #expect(recovered.first?.error == nil)
    #expect(recovered.count == 1 && recovered[0].state == .deleting)
    let execution = try await store.execution(id: executionID)
    #expect(execution.state == .failed && execution.reason == .lost)
    #expect(execution.exitCode == nil && execution.signal == nil)
    #expect(try await store.operation(id: executionOperationID).state == .failed)
    #expect(try await store.cleanupIntent(vmID: "job-worker-loss")?.state == "removing")
    #expect(try await store.run(id: handle.runID).terminationConfirmedAt != nil)
    #expect(try await store.run(id: handle.runID).liveReservationBytes == 0)
}

@Test func journalReaderRejectsUnsafeAndForeignFiles() throws {
    let root = try temporaryRoot("journal")
    defer { try? FileManager.default.removeItem(at: root) }
    let journalURL = root.appendingPathComponent("events.jsonl")
    var writer: WorkerJournal? = try WorkerJournal(
        url: journalURL, runID: "run-journal", workerID: "worker-journal")
    _ = try writer?.append(kind: "starting", durable: true)
    _ = try writer?.append(kind: "ready", durable: true)
    writer = nil
    let handle = ManagedWorkerHandle(
        runID: "run-journal", workerInstanceID: "worker-journal", pid: 1,
        processStartIdentity: "1:1", controlSocket: root.appendingPathComponent("sock"),
        journal: journalURL, reconnectSecret: Data(repeating: 1, count: 32))
    let reader = StrictWorkerJournalReader()
    #expect(try reader.events(from: handle, after: 0, through: 2).count == 2)
    #expect(try reader.events(from: handle, after: 1, through: 2).map(\.sequence) == [2])
    #expect(try reader.events(from: handle, after: 0, through: 1).map(\.sequence) == [1])
    let validData = try Data(contentsOf: journalURL)
    var futurePartial = validData
    futurePartial.append(Data("{\"sequence\":3".utf8))
    try futurePartial.write(to: journalURL)
    #expect(try reader.events(from: handle, after: 0, through: 2).count == 2)
    try validData.write(to: journalURL)

    let foreign = ManagedWorkerHandle(
        runID: handle.runID, workerInstanceID: "different-worker", pid: 1,
        processStartIdentity: "1:1", controlSocket: handle.controlSocket,
        journal: journalURL, reconnectSecret: handle.reconnectSecret)
    #expect(throws: ManagerError.self) {
        try reader.events(from: foreign, after: 0, through: 2)
    }
    #expect(throws: ManagerError.self) {
        try StrictWorkerJournalReader(maximumBytes: 1).events(
            from: handle, after: 0, through: 2)
    }

    try FileManager.default.setAttributes(
        [.posixPermissions: 0o644], ofItemAtPath: journalURL.path)
    #expect(throws: ManagerError.self) {
        try reader.events(from: handle, after: 0, through: 2)
    }
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: journalURL.path)

    let symlink = root.appendingPathComponent("events-link.jsonl")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: journalURL)
    let linked = ManagedWorkerHandle(
        runID: handle.runID, workerInstanceID: handle.workerInstanceID, pid: 1,
        processStartIdentity: "1:1", controlSocket: handle.controlSocket,
        journal: symlink, reconnectSecret: handle.reconnectSecret)
    #expect(throws: ManagerError.self) {
        try reader.events(from: linked, after: 0, through: 2)
    }

    var truncated = try Data(contentsOf: journalURL); truncated.removeLast()
    try truncated.write(to: journalURL)
    #expect(throws: ManagerError.self) {
        try reader.events(from: handle, after: 0, through: 2)
    }
    let text = try #require(String(data: validData, encoding: .utf8))
    let gapped = text.replacingOccurrences(of: "\"sequence\":2", with: "\"sequence\":3")
    try Data(gapped.utf8).write(to: journalURL)
    #expect(throws: ManagerError.self) {
        try reader.events(from: handle, after: 0, through: 3)
    }
}

@Test func responseProofBindsEveryLifecycleField() throws {
    let secret = Data(repeating: 9, count: 32)
    let auth = try ReconnectAuthenticator(secret: secret, runID: "run-proof")
    let nonce = String(repeating: "a", count: 64)
    let proof = auth.responseProof(
        nonce: nonce, workerInstanceID: "worker-proof", phase: .ready,
        lastJournalSequence: 7, helperStatus: .ready)
    let valid = WorkerControlResponse(
        runId: "run-proof", workerInstanceId: "worker-proof", nonce: nonce,
        proof: proof, phase: .ready, lastJournalSequence: 7, helperStatus: .ready)
    #expect(auth.verifyResponse(valid, nonce: nonce))
    let changed = WorkerControlResponse(
        runId: "run-proof", workerInstanceId: "worker-proof", nonce: nonce,
        proof: proof, phase: .degraded, lastJournalSequence: 7, helperStatus: .ready)
    #expect(!auth.verifyResponse(changed, nonce: nonce))
}

@Test func differentVMsProgressWhileOneVMRejectsConflict() async throws {
    let root = try temporaryRoot("parallel")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    try await createVM(store: store, id: "parallel-a")
    try await createVM(store: store, id: "parallel-b")
    func handle(_ id: String, pid: Int32) -> ManagedWorkerHandle {
        ManagedWorkerHandle(
            runID: "run-\(id)", workerInstanceID: "worker-\(id)", pid: pid,
            processStartIdentity: "\(pid):1",
            controlSocket: root.appendingPathComponent("\(id).sock"),
            journal: root.appendingPathComponent("\(id).jsonl"),
            reconnectSecret: Data(repeating: UInt8(pid), count: 32))
    }
    let runtime = MultiRuntime([
        "run-parallel-a": handle("parallel-a", pid: 11),
        "run-parallel-b": handle("parallel-b", pid: 12),
    ])
    let control = BlockingControl(blockedRun: "run-parallel-a")
    let admission = try ResourceAdmissionController(
        store: store, root: root, sampler: FixedSampler(), budget: testBudget())
    let manager = LifecycleManager(
        store: store, admission: admission, runtime: runtime, control: control,
        journal: FakeJournal(records: records(["starting", "ready"])))
    let first = Task {
        try await manager.start(ManagerStartRequest(
            run: runRequest("parallel-a"), expectedFilesystemDevice: 7))
    }
    for _ in 0..<100 {
        if await control.hasEntered() { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await control.hasEntered())
    let second = try await manager.start(ManagerStartRequest(
        run: runRequest("parallel-b"), expectedFilesystemDevice: 7))
    #expect(second.observedState == .running)
    await #expect(throws: ManagerError.self) {
        try await manager.stop(ManagerStopRequest(
            vmID: "parallel-a", runID: "run-parallel-a", operationID: "conflict-a"))
    }
    await control.release()
    #expect(try await first.value.observedState == .running)
}

private func readExactly(_ count: Int, descriptor: Int32) throws -> Data {
    var data = Data(count: count); var offset = 0
    try data.withUnsafeMutableBytes { raw in
        while offset < count {
            let received = LibC.read(
                descriptor, raw.baseAddress!.advanced(by: offset), count - offset)
            guard received > 0 else { throw ManagerError.control("test server read") }
            offset += received
        }
    }
    return data
}

private func readFrame(_ descriptor: Int32) throws -> Data {
    let header = try readExactly(4, descriptor: descriptor)
    let count = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    return try readExactly(Int(count), descriptor: descriptor)
}

private func writeFrame(_ data: Data, descriptor: Int32) throws {
    let count = UInt32(data.count)
    var frame = Data([
        UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
        UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count),
    ]); frame.append(data)
    try frame.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let written = LibC.write(
                descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            guard written > 0 else { throw ManagerError.control("test server write") }
            offset += written
        }
    }
}

private func serveControlResponse(
    listener: Int32, secret: Data, runID: String, workerID: String, forged: Bool,
    phase: WorkerControlPhase = .ready, delaySeconds: UInt32 = 0
) async throws {
    try await Task.detached {
        let connection = LibC.accept(listener, nil, nil)
        guard connection >= 0 else { throw ManagerError.control("test accept") }
        defer { close(connection) }
        let request = try JSONDecoder().decode(
            WorkerControlRequest.self, from: readFrame(connection))
        if delaySeconds > 0 { sleep(delaySeconds) }
        let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
        try authenticator.authenticate(request)
        let signedPhase = phase
        let returnedPhase: WorkerControlPhase = forged ? .degraded : signedPhase
        let proof = authenticator.responseProof(
            nonce: request.nonce, workerInstanceID: workerID, phase: signedPhase,
            lastJournalSequence: 2, helperStatus: .ready)
        let response = WorkerControlResponse(
            runId: runID, workerInstanceId: workerID, nonce: request.nonce,
            proof: proof, phase: returnedPhase, lastJournalSequence: 2,
            helperStatus: .ready)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try writeFrame(try encoder.encode(response), descriptor: connection)
    }.value
}

/// W09B3: a worker answers `stop` only after the guest is down, which can take
/// longer than the 5 s other control requests allow.
@Test func unixControlStopWaitsForASlowGracefulShutdown() async throws {
    let root = URL(fileURLWithPath: "/tmp/kc-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let secret = Data(repeating: 5, count: 32)
    let socket = root.appendingPathComponent("slow.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
    defer { close(listener) }
    let handle = ManagedWorkerHandle(
        runID: "run-slow-stop", workerInstanceID: "worker-slow-stop", pid: 2,
        processStartIdentity: "2:1", controlSocket: socket,
        journal: root.appendingPathComponent("unused"), reconnectSecret: secret)
    async let server: Void = serveControlResponse(
        listener: listener, secret: secret, runID: handle.runID,
        workerID: handle.workerInstanceID, forged: false, phase: .stopped, delaySeconds: 7)
    let response = try await UnixWorkerControlClient().stop(handle)
    try await server
    #expect(response.phase == .stopped)
    #expect(UnixWorkerControlClient.stopReceiveTimeoutSeconds >= 30)
}

@Test func unixControlClientAcceptsBoundResponseAndRejectsTampering() async throws {
    let root = URL(fileURLWithPath: "/tmp/kc-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let secret = Data(repeating: 4, count: 32)
    let client = UnixWorkerControlClient()

    let validSocket = root.appendingPathComponent("valid.sock")
    let validListener = try WorkerControlServer.makeOwnerOnlyListener(at: validSocket)
    defer { close(validListener) }
    let validHandle = ManagedWorkerHandle(
        runID: "run-control", workerInstanceID: "worker-control", pid: 2,
        processStartIdentity: "2:1", controlSocket: validSocket,
        journal: root.appendingPathComponent("unused"), reconnectSecret: secret)
    async let validServer: Void = serveControlResponse(
        listener: validListener, secret: secret, runID: validHandle.runID,
        workerID: validHandle.workerInstanceID, forged: false)
    let valid = try await client.status(validHandle)
    try await validServer
    #expect(valid.phase == .ready)

    let forgedSocket = root.appendingPathComponent("forged.sock")
    let forgedListener = try WorkerControlServer.makeOwnerOnlyListener(at: forgedSocket)
    defer { close(forgedListener) }
    let forgedHandle = ManagedWorkerHandle(
        runID: validHandle.runID, workerInstanceID: validHandle.workerInstanceID, pid: 2,
        processStartIdentity: "2:1", controlSocket: forgedSocket,
        journal: validHandle.journal, reconnectSecret: secret)
    async let forgedServer: Void = serveControlResponse(
        listener: forgedListener, secret: secret, runID: forgedHandle.runID,
        workerID: forgedHandle.workerInstanceID, forged: true)
    await #expect(throws: ManagerError.self) { try await client.status(forgedHandle) }
    try await forgedServer
}

private func canonicalDirectory(_ url: URL) -> URL {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buffer) != nil else { return url }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

/// Creates a stopped VM whose spec grants one writable host directory, then
/// applies `mutate` to that directory and attempts a start.
private func startWithMutatedShare(
    _ label: String, mutate: (URL, URL) throws -> Void
) async throws -> (error: Error?, launches: Int, runExists: Bool) {
    let root = canonicalDirectory(try temporaryRoot("share-\(label)"))
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: source, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let share = ShareGrantRequest(source: source.path, destination: "/work", readOnly: false)
    let grants = try ShareGrantAuthorizer.authorize(
        [share], koalaRoots: [root.appendingPathComponent("state")], at: fixedTime)
    let spec = try JSONSerialization.data(withJSONObject: [
        "name": label,
        "shares": [["source": source.path, "destination": "/work", "readOnly": false]],
    ] as [String: Any], options: [.sortedKeys])
    let store = try StateStore(root: root.appendingPathComponent("state"))
    _ = try await store.createVM(VMCreation(
        id: label, name: label, mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: spec, imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: "create-\(label)", createdAt: fixedTime,
        shareGrants: grants))
    _ = try await store.completeCreation(
        vmID: label, operationID: "create-\(label)", completedAt: fixedTime)
    try mutate(source, root)

    let handle = ManagedWorkerHandle(
        runID: "run-\(label)", workerInstanceID: "worker-\(label)", pid: 4321,
        processStartIdentity: "4321:1", controlSocket: root.appendingPathComponent("w.sock"),
        journal: root.appendingPathComponent("j.jsonl"),
        reconnectSecret: Data(repeating: 7, count: 32))
    let runtime = FakeRuntime(handle: handle)
    let manager = LifecycleManager(
        store: store,
        admission: try ResourceAdmissionController(
            store: store, root: root, sampler: FixedSampler(), budget: testBudget()),
        runtime: runtime,
        control: FakeControl(
            status: response(run: handle.runID, worker: handle.workerInstanceID,
                             phase: .ready, highWater: 2),
            stop: response(run: handle.runID, worker: handle.workerInstanceID,
                           phase: .stopped, highWater: 2)),
        journal: FakeJournal(records: records(["starting", "ready"])),
        configuration: ManagerConfiguration(readinessAttempts: 2, readinessPollNanoseconds: 1))
    var failure: Error?
    do {
        _ = try await manager.start(ManagerStartRequest(
            run: runRequest(label), expectedFilesystemDevice: 7))
    } catch { failure = error }
    let runExists = (try? await store.run(id: "run-\(label)")) != nil
    return (failure, await runtime.launchCount, runExists)
}

@Test func unchangedShareGrantBootsAndMutationsFailBeforeWorkerAuthority() async throws {
    let unchanged = try await startWithMutatedShare("unchanged") { _, _ in }
    #expect(unchanged.error == nil && unchanged.launches == 1 && unchanged.runExists)

    let mutations: [(String, (URL, URL) throws -> Void)] = [
        ("replaced", { source, root in
            try FileManager.default.moveItem(
                at: source, to: root.appendingPathComponent("away"))
            try FileManager.default.createDirectory(
                at: source, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }),
        ("renamed", { source, root in
            try FileManager.default.moveItem(
                at: source, to: root.appendingPathComponent("away"))
        }),
        ("symlink", { source, root in
            let target = root.appendingPathComponent("target")
            try FileManager.default.moveItem(at: source, to: target)
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
        }),
        ("broadened", { source, _ in
            #expect(chmod(source.path, 0o770) == 0)
        }),
        ("file", { source, _ in
            try FileManager.default.removeItem(at: source)
            _ = FileManager.default.createFile(atPath: source.path, contents: Data())
        }),
    ]
    for (label, mutate) in mutations {
        let result = try await startWithMutatedShare(label, mutate: mutate)
        guard case .grantRequired? = result.error as? ManagerError else {
            Issue.record("\(label): expected GRANT_REQUIRED, got \(String(describing: result.error))")
            continue
        }
        #expect(result.launches == 0 && !result.runExists, "\(label)")
    }
}

@Test func confirmedTerminationReleasesScratchAndRecoveryReconciles() async throws {
    let value = try await context("scratch")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("scratch"), expectedFilesystemDevice: 7))
    #expect(await value.runtime.releasedScratch.isEmpty, "live run keeps its scratch")
    _ = await value.manager.recover()
    #expect(await value.runtime.reconciledKeeping.last == ["run-scratch"])
    _ = try await value.manager.stop(ManagerStopRequest(
        vmID: "scratch", runID: "run-scratch", operationID: "stop-scratch"))
    #expect(await value.runtime.releasedScratch == ["run-scratch"])
    _ = await value.manager.recover()
    #expect(await value.runtime.reconciledKeeping.last == [])
}

@Test func confirmedTerminationRemovesTheRunDirectoryAfterTheFinalizer() async throws {
    // C18: the directory goes once the run's console has been drained.
    let value = try await context("rundir")
    defer { try? FileManager.default.removeItem(at: value.root) }
    let order = OrderLog()
    await value.manager.installRunFinalizer { runID in await order.add("finalized \(runID)") }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("rundir"), expectedFilesystemDevice: 7))
    #expect(await value.runtime.removedDirectories.isEmpty, "a live run keeps its directory")
    _ = try await value.manager.stop(ManagerStopRequest(
        vmID: "rundir", runID: "run-rundir", operationID: "stop-rundir"))
    #expect(await value.runtime.removedDirectories == ["run-rundir"])
    #expect(await order.entries == ["finalized run-rundir"])
}

@Test func theStartupSweepRemovesOnlyTerminatedRunsAfterTheirConsoleDrains() async throws {
    // C18: a terminated run's directory, left by an earlier manager, goes;
    // a live run's, an unknown run's, and one whose drain fails stay.
    let value = try await context("sweep")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("sweep"), expectedFilesystemDevice: 7))
    await value.runtime.setDirectories(["run-sweep", "run-unknown"])
    let drained = OrderLog()
    #expect(await value.manager.sweepFinishedRunDirectories { runID in await drained.add(runID); return true } == 0)
    #expect(await value.runtime.removedDirectories.isEmpty, "live and unknown runs keep their directories")
    #expect(await drained.entries.isEmpty)
    _ = try await value.manager.stop(ManagerStopRequest(
        vmID: "sweep", runID: "run-sweep", operationID: "stop-sweep"))
    // As if an earlier manager had confirmed the termination and stopped there.
    await value.runtime.setDirectories(["run-sweep", "run-unknown"])
    #expect(await value.manager.sweepFinishedRunDirectories { _ in false } == 0, "a failed drain keeps it")
    #expect(await value.manager.sweepFinishedRunDirectories { runID in await drained.add(runID); return true } == 1)
    #expect(await drained.entries == ["run-sweep"])
    #expect(await value.runtime.directories == ["run-unknown"])
}

private actor OrderLog {
    private(set) var entries: [String] = []
    func add(_ value: String) { entries.append(value) }
}


private actor CountingSecretResolver: GuestSecretResolving {
    private(set) var requested: [[String]] = []
    let missing: Set<String>

    init(missing: Set<String> = []) { self.missing = missing }

    func resolve(_ references: [GuestSecretReference]) async throws -> GuestSecretMaterial {
        requested.append(references.map(\.name))
        return try await NamedGuestSecretResolver { name in
            if self.missing.contains(name) { throw CocoaError(.fileNoSuchFile) }
            return Data("value-of-\(name)".utf8)
        }.resolve(references)
    }
}

private func startWithSecrets(
    _ label: String, secrets: [[String: String]]?, resolver: CountingSecretResolver?
) async throws -> (error: Error?, runtime: FakeRuntime, runExists: Bool) {
    let root = try temporaryRoot(label)
    defer { try? FileManager.default.removeItem(at: root) }
    var object: [String: Any] = ["name": label]
    if let secrets { object["secrets"] = secrets }
    let spec = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let store = try StateStore(root: root.appendingPathComponent("state"))
    _ = try await store.createVM(VMCreation(
        id: label, name: label, mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: spec, imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: "create-\(label)", createdAt: fixedTime))
    _ = try await store.completeCreation(
        vmID: label, operationID: "create-\(label)", completedAt: fixedTime)
    let handle = ManagedWorkerHandle(
        runID: "run-\(label)", workerInstanceID: "worker-\(label)", pid: 4321,
        processStartIdentity: "4321:1", controlSocket: root.appendingPathComponent("w.sock"),
        journal: root.appendingPathComponent("j.jsonl"),
        reconnectSecret: Data(repeating: 7, count: 32))
    let runtime = FakeRuntime(handle: handle)
    let manager = LifecycleManager(
        store: store,
        admission: try ResourceAdmissionController(
            store: store, root: root, sampler: FixedSampler(), budget: testBudget()),
        runtime: runtime,
        control: FakeControl(
            status: response(run: handle.runID, worker: handle.workerInstanceID,
                             phase: .ready, highWater: 2),
            stop: response(run: handle.runID, worker: handle.workerInstanceID,
                           phase: .stopped, highWater: 2)),
        journal: FakeJournal(records: records(["starting", "ready"])),
        configuration: ManagerConfiguration(readinessAttempts: 2, readinessPollNanoseconds: 1),
        secrets: resolver)
    var failure: Error?
    do {
        _ = try await manager.start(ManagerStartRequest(
            run: runRequest(label), expectedFilesystemDevice: 7))
    } catch { failure = error }
    let runExists = (try? await store.run(id: "run-\(label)")) != nil
    return (failure, runtime, runExists)
}

@Test func secretsResolveBeforeAdmissionAndOnlyWhenNamed() async throws {
    let references: [[String: String]] = [
        ["name": "db-token", "mode": "file", "destination": "/run/secrets/db"],
        ["name": "api.key", "mode": "environment", "variable": "API_KEY"],
    ]
    // A secret-free start looks nothing up and launches with no secrets.
    let quiet = CountingSecretResolver()
    let free = try await startWithSecrets("secret-free", secrets: nil, resolver: quiet)
    #expect(free.error == nil && free.runExists)
    #expect(await quiet.requested.isEmpty)
    #expect(await free.runtime.launchCount == 1)
    #expect(await free.runtime.launchedSecrets == nil)

    // Named secrets are resolved in spec order and reach the launch only.
    let resolver = CountingSecretResolver()
    let named = try await startWithSecrets("secret-named", secrets: references, resolver: resolver)
    #expect(named.error == nil)
    #expect(await resolver.requested == [["db-token", "api.key"]])
    let launched = try #require(await named.runtime.launchedSecrets)
    #expect(launched.map(\.0) == [
        GuestSecretReference(name: "db-token", target: .file(destination: "/run/secrets/db")),
        GuestSecretReference(name: "api.key", target: .environment(variable: "API_KEY")),
    ])
    #expect(launched.map { String(decoding: $0.1, as: UTF8.self) }
        == ["value-of-db-token", "value-of-api.key"])

    // An environment value must be text without NUL.
    let binary = try await NamedGuestSecretResolver { _ in Data([65, 0, 66]) }.resolve([
        GuestSecretReference(name: "file-ok", target: .file(destination: "/run/secrets/b")),
    ])
    #expect(binary.count == 1)
    await #expect(throws: ManagerError.self) {
        _ = try await NamedGuestSecretResolver { _ in Data([65, 0, 66]) }.resolve([
            GuestSecretReference(name: "env", target: .environment(variable: "ENV_VALUE")),
        ])
    }

    // A missing value or an absent resolver fails before any run exists.
    for (label, candidate) in [("secret-missing", CountingSecretResolver(missing: ["api.key"])),
                               ("secret-unwired", nil)] {
        let result = try await startWithSecrets(label, secrets: references, resolver: candidate)
        guard case .grantRequired(let detail)? = result.error as? ManagerError else {
            Issue.record("\(label): expected GRANT_REQUIRED, got \(String(describing: result.error))")
            continue
        }
        #expect(!detail.contains("value-of"), "\(label)")
        #expect(await result.runtime.launchCount == 0 && !result.runExists, "\(label)")
    }
}


@Test func aBootTornDownDuringStartIsAConfirmedFailure() async throws {
    let value = try await context("teardown", status: .stopped, statusHighWater: 3,
                                  journalKinds: ["starting", "boot-failed", "stopped"])
    defer { try? FileManager.default.removeItem(at: value.root) }
    let stopping = response(run: value.handle.runID, worker: value.handle.workerInstanceID,
                            phase: .stopping, highWater: 2)
    await value.control.setStatusSequence([stopping])
    let vm = try await value.manager.start(ManagerStartRequest(
        run: runRequest("teardown"), expectedFilesystemDevice: 7))
    #expect(vm.observedState == .failed)
    #expect(try await value.store.operation(id: "start-teardown").errorCode == "BOOT_FAILED")
    // C21: a boot that failed without a journaled reason has none.
    #expect(try await value.store.latestFailure(vmID: "teardown")?.reason == nil)
}

@Test func aBootFailureTheWorkerExplainedKeepsItsReason() async throws {
    let reason = "Koala's guest unit koala-network.service failed (exit-code): bind: address in use"
    let value = try await context(
        "explained", status: .stopped, statusHighWater: 3,
        journalKinds: ["starting", "boot-failed", "stopped"],
        journalMetadata: ["boot-failed": """
            {"error":"the guest isn't ready: \(reason)","reason":"\(reason)"}
            """])
    defer { try? FileManager.default.removeItem(at: value.root) }
    let vm = try await value.manager.start(ManagerStartRequest(
        run: runRequest("explained"), expectedFilesystemDevice: 7))
    #expect(vm.observedState == .failed)
    let failure = try await value.store.latestFailure(vmID: "explained")
    #expect(failure?.code == "BOOT_FAILED")
    #expect(failure?.reason == reason)
}

private func admitWithoutStart(_ value: Context, _ id: String) async throws {
    _ = try await value.store.beginAdmittedRun(RunCreation(
        id: "run-\(id)", vmID: id, operationID: "start-\(id)",
        ownerInstanceID: "worker-\(id)", ownerPID: 4321,
        ownerStartIdentity: "4321:1", createdAt: fixedTime,
        leases: [], reservations: runRequest(id).reservations),
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 10_000, memoryReserveBytes: 0,
            filesystemCapacityBytes: 10_000, filesystemAvailableBytes: 9_000,
            diskReserveBytes: 0))
}

private func settled(_ store: StateStore, _ id: String) async throws -> VMSnapshot {
    for _ in 0..<500 {
        let vm = try await store.vm(id: id)
        if vm.observedState != .starting && vm.observedState != .stopping { return vm }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
    return try await store.vm(id: id)
}

/// S04A1: a run whose worker was launched, but whose identity the manager
/// never bound (it stopped in between).
private func admitUnbound(_ value: Context, _ id: String) async throws {
    _ = try await value.store.beginAdmittedRun(RunCreation(
        id: "run-\(id)", vmID: id, operationID: "start-\(id)",
        ownerInstanceID: "worker-\(id)", ownerPID: nil,
        ownerStartIdentity: nil, createdAt: fixedTime,
        leases: [], reservations: runRequest(id).reservations),
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 10_000, memoryReserveBytes: 0,
            filesystemCapacityBytes: 10_000, filesystemAvailableBytes: 9_000,
            diskReserveBytes: 0))
}

// S04A1: recovery binds the identity the worker was spawned with, and the
// boot finishes; nothing is launched again.
@Test func recoveryBindsAWorkerLaunchedButNotYetBound() async throws {
    let value = try await context("unbound")
    defer { try? FileManager.default.removeItem(at: value.root) }
    try await admitUnbound(value, "unbound")
    #expect(try await value.store.run(id: "run-unbound").ownerPID == nil)
    _ = await value.manager.recover()
    let vm = try await settled(value.store, "unbound")
    #expect(vm.observedState == .running)
    let run = try await value.store.run(id: "run-unbound")
    #expect(run.ownerPID == value.handle.pid && run.ownerStartIdentity == value.handle.processStartIdentity)
    #expect(try await value.store.operation(id: "start-unbound").state == .succeeded)
    #expect(await value.runtime.launchCount == 0)
}

// S04A1: an older manager left such a run TerminationUnknown, with its worker
// still running; the next recovery binds it and reattaches.
@Test func recoveryHealsAnUnboundRunLeftTerminationUnknown() async throws {
    let value = try await context("unbound-unknown")
    defer { try? FileManager.default.removeItem(at: value.root) }
    try await admitUnbound(value, "unbound-unknown")
    _ = try await value.store.recordTerminationUnknown(
        runID: "run-unbound-unknown", ownerInstanceID: "worker-unbound-unknown",
        operationID: "start-unbound-unknown", errorCode: "WORKER_IDENTITY_UNCERTAIN",
        recordedAt: fixedTime)
    #expect(try await value.store.vm(id: "unbound-unknown").observedState == .terminationUnknown)
    _ = await value.manager.recover()
    #expect(try await value.store.vm(id: "unbound-unknown").observedState == .running)
    #expect(try await value.store.run(id: "run-unbound-unknown").ownerPID == value.handle.pid)
}

// S04A1: a start the manager stopped in before any worker existed fails as
// interrupted, releasing what it held.
@Test func aStartInterruptedBeforeAnyWorkerFailsAsInterrupted() async throws {
    let value = try await context("never")
    defer { try? FileManager.default.removeItem(at: value.root) }
    try await admitUnbound(value, "never")
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"source\":\"run-directory-absent\"}".utf8)))
    _ = await value.manager.recover()
    let vm = try await value.store.vm(id: "never")
    #expect(vm.observedState == .failed)
    #expect(try await value.store.operation(id: "start-never").errorCode == "START_INTERRUPTED")
    #expect(try await value.store.run(id: "run-never").liveReservationBytes == 0)
}

// S04A1: the manager recorded a stop, then stopped before telling the
// worker (still ready); recovery finishes the stop instead of leaving the VM
// TerminationUnknown with its worker running.
@Test func recoveryFinishesAStopTheWorkerNeverReceived() async throws {
    let value = try await context("stop-unsent")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("stop-unsent"), expectedFilesystemDevice: 7))
    _ = try await value.store.beginStop(LifecycleOperationRequest(
        id: "stop-stop-unsent", vmID: "stop-unsent", runID: "run-stop-unsent", kind: "stop",
        createdAt: fixedTime))
    #expect(try await value.store.vm(id: "stop-unsent").observedState == .stopping)
    _ = await value.manager.recover()
    let vm = try await settled(value.store, "stop-unsent")
    #expect(vm.observedState == .stopped)
    #expect(try await value.store.operation(id: "stop-stop-unsent").state == .succeeded)
    #expect(try await value.store.run(id: "run-stop-unsent").liveReservationBytes == 0)
}

// S04A1: binding outside recovery is still for Starting only.
@Test func bindingAnIdentityOutsideRecoveryStaysStartingOnly() async throws {
    let value = try await context("bind-rule")
    defer { try? FileManager.default.removeItem(at: value.root) }
    try await admitUnbound(value, "bind-rule")
    _ = try await value.store.recordTerminationUnknown(
        runID: "run-bind-rule", ownerInstanceID: "worker-bind-rule",
        operationID: "start-bind-rule", errorCode: "WORKER_IDENTITY_UNCERTAIN", recordedAt: fixedTime)
    await #expect(throws: StateStoreError.self) {
        _ = try await value.store.bindRunProcessIdentity(
            runID: "run-bind-rule", ownerInstanceID: "worker-bind-rule", pid: 4321, startIdentity: "4321:1")
    }
    _ = try await value.store.bindRunProcessIdentity(
        runID: "run-bind-rule", ownerInstanceID: "worker-bind-rule", pid: 4321, startIdentity: "4321:1",
        recovering: true)
    // Bound once; another identity is refused even in recovery.
    await #expect(throws: StateStoreError.self) {
        _ = try await value.store.bindRunProcessIdentity(
            runID: "run-bind-rule", ownerInstanceID: "worker-bind-rule", pid: 9999, startIdentity: "9999:1",
            recovering: true)
    }
}

// W07C: a manager that died while a worker booted resumes that boot.
@Test func recoveryResumesABootStillInProgress() async throws {
    let value = try await context("resume")
    defer { try? FileManager.default.removeItem(at: value.root) }
    try await admitWithoutStart(value, "resume")
    let starting = response(run: value.handle.runID, worker: value.handle.workerInstanceID,
                            phase: .starting, highWater: 1)
    await value.control.setStatusSequence([starting])
    let recovered = await value.manager.recover()
    #expect(recovered.first?.state == .starting)
    let vm = try await settled(value.store, "resume")
    #expect(vm.observedState == .running)
    #expect(try await value.store.operation(id: "start-resume").state == .succeeded)
    #expect(await value.runtime.launchCount == 0)
}

@Test func aResumedBootThatFailsIsAConfirmedFailure() async throws {
    let value = try await context("resume-fail", status: .stopped, statusHighWater: 3,
                                  journalKinds: ["starting", "boot-failed", "stopped"])
    defer { try? FileManager.default.removeItem(at: value.root) }
    try await admitWithoutStart(value, "resume-fail")
    let starting = response(run: value.handle.runID, worker: value.handle.workerInstanceID,
                            phase: .starting, highWater: 1)
    await value.control.setStatusSequence([starting])
    _ = await value.manager.recover()
    let vm = try await settled(value.store, "resume-fail")
    #expect(vm.observedState == .failed)
    #expect(try await value.store.operation(id: "start-resume-fail").errorCode == "BOOT_FAILED")
    #expect(try await value.store.run(id: "run-resume-fail").liveReservationBytes == 0)
}

// W07C: an explicit stop resolves TerminationUnknown through worker evidence.
@Test func anExplicitStopResolvesTerminationUnknown() async throws {
    let value = try await context("unknown-stop", status: .degraded)
    defer { try? FileManager.default.removeItem(at: value.root) }
    let uncertain = try await value.manager.start(ManagerStartRequest(
        run: runRequest("unknown-stop"), expectedFilesystemDevice: 7))
    #expect(uncertain.observedState == .terminationUnknown)
    let stopped = try await value.manager.stop(ManagerStopRequest(
        vmID: "unknown-stop", runID: "run-unknown-stop", operationID: "stop-unknown-stop"))
    #expect(stopped.observedState == .stopped)
    #expect(try await value.store.run(id: "run-unknown-stop").liveReservationBytes == 0)
}

private actor Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
}

// W08A3: readers share a VM; a lifecycle mutation waits for them and
// refuses new ones, instead of failing user requests with CONFLICT.
@Test func readersShareAVMAndMutationsWaitForThem() async throws {
    let value = try await context("shared")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("shared"), expectedFilesystemDevice: 7))
    let gate = Gate()
    let holding = Task {
        try await value.manager.withReadyWorker(vmID: "shared", runID: "run-shared") { _, _, _ in
            await gate.wait(); return 1
        }
    }
    try await Task.sleep(for: .milliseconds(50))
    let second = try await value.manager.withReadyWorker(vmID: "shared", runID: "run-shared") { _, _, _ in 2 }
    #expect(second == 2, "a second reader is not blocked by the first")

    let stopping = Task {
        try await value.manager.stop(ManagerStopRequest(
            vmID: "shared", runID: "run-shared", operationID: "stop-shared"))
    }
    try await Task.sleep(for: .milliseconds(50))
    await #expect(throws: ManagerError.self, "new readers are refused while a mutation waits") {
        _ = try await value.manager.withReadyWorker(vmID: "shared", runID: "run-shared") { _, _, _ in 3 }
    }
    await gate.release()
    #expect(try await holding.value == 1)
    #expect(try await stopping.value.observedState == .stopped, "the stop proceeded after the reader")
}

// L09F2: a worker that just died, its owner still found, refuses its control
// socket with the real client's error; readers get a ManagerError (which the
// execution service answers keyed retries from), not an unknown error.
@Test func aRefusedControlSocketIsAnUnavailableWorker() async throws {
    let value = try await context("refused")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("refused"), expectedFilesystemDevice: 7))
    await value.control.setStatusError(WorkerError.backend("connect control client: errno 111"))
    await #expect(throws: ManagerError.self) {
        _ = try await value.manager.withReadyWorker(vmID: "refused", runID: "run-refused") { _, _, _ in 1 }
    }
    await value.control.setStatusError(nil)
    #expect(try await value.manager.withReadyWorker(vmID: "refused", runID: "run-refused") { _, _, _ in 2 } == 2)
}

// C42 (#426): requests at once each ask the worker for its high-water, then
// ingest. One that asked first can find the journal already ingested past its
// answer by another; that is the same journal, not an unavailable guest.
@Test func aStatusOlderThanTheIngestedJournalIsNotAnError() async throws {
    let value = try await context(
        "overtaken", statusHighWater: 4, journalKinds: ["starting", "ready", "tick", "tick"])
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("overtaken"), expectedFilesystemDevice: 7))
    #expect(try await value.manager.withReadyWorker(vmID: "overtaken", runID: "run-overtaken") { _, _, _ in 1 } == 1)
    #expect(try await value.store.run(id: "run-overtaken").lastIngestedSequence == 4)
    await value.control.setStatusSequence([response(
        run: "run-overtaken", worker: "worker-overtaken", phase: .ready, highWater: 2)])
    #expect(try await value.manager.withReadyWorker(vmID: "overtaken", runID: "run-overtaken") { _, _, _ in 2 } == 2)
    #expect(try await value.store.run(id: "run-overtaken").lastIngestedSequence == 4)
    // A worker that vouches for more than its journal holds is still refused.
    await value.control.setStatusSequence([response(
        run: "run-overtaken", worker: "worker-overtaken", phase: .ready, highWater: 5)])
    await #expect(throws: ManagerError.journal("journal does not reach authenticated high-water")) {
        _ = try await value.manager.withReadyWorker(vmID: "overtaken", runID: "run-overtaken") { _, _, _ in 3 }
    }
}

// C52 (#463): a read whose boundary another request's release passed while
// it awaited the store reads the boundary again, and succeeds. (The fake's
// boundary doesn't move; `readPastReleases` below scripts one that does.)
@Test func aReadOvertakenByAnotherRequestsReleaseReadsItsBoundaryAgain() async throws {
    let released = ReleasedReads()
    let value = try await context(
        "released", statusHighWater: 2, journalKinds: ["starting", "ready", "tick", "tick"],
        released: released)
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("released"), expectedFilesystemDevice: 7))
    await value.control.setStatusSequence([response(
        run: "run-released", worker: "worker-released", phase: .ready, highWater: 4)])
    released.set(1)
    #expect(try await value.manager.withReadyWorker(vmID: "released", runID: "run-released") { _, _, _ in 1 } == 1)
    #expect(released.reads == 2)
    #expect(try await value.store.run(id: "run-released").lastIngestedSequence == 4)
}

// C52: a release past a boundary that hasn't moved is a real fault.
@Test func aReadReleasedPastEveryTimeIsAJournalFailure() async throws {
    let released = ReleasedReads()
    let value = try await context(
        "always", statusHighWater: 2, journalKinds: ["starting", "ready", "tick"], released: released)
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(
        run: runRequest("always"), expectedFilesystemDevice: 7))
    await value.control.setStatusSequence([response(
        run: "run-always", worker: "worker-always", phase: .ready, highWater: 3)])
    released.set(2)
    await #expect(throws: ManagerError.journal("journal released past the ingested records")) {
        _ = try await value.manager.withReadyWorker(vmID: "always", runID: "run-always") { _, _, _ in 2 }
    }
    #expect(released.reads == 2)
    #expect(try await value.store.run(id: "run-always").lastIngestedSequence == 2)
}

/// C52: scripted store boundaries and journal reads for `readPastReleases`.
private final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private var boundaries: [Int64]
    private(set) var readsFrom: [Int64] = []
    let releasedFrom: Set<Int64>
    init(boundaries: [Int64], releasedFrom: Set<Int64>) {
        self.boundaries = boundaries; self.releasedFrom = releasedFrom
    }
    func boundary() -> Int64 { lock.withLock { boundaries.removeFirst() } }
    func read(_ after: Int64) throws -> [WorkerEventInput] {
        lock.withLock { readsFrom.append(after) }
        if releasedFrom.contains(after) {
            throw ManagerError.journalReleased("journal released past the ingested records")
        }
        return records(["a", "b", "c", "d", "e"]).filter { $0.sequence > after && $0.sequence <= 5 }
    }
    func run(through reported: Int64 = 5) async throws -> [WorkerEventInput]? {
        try await LifecycleManager.readPastReleases(
            through: reported, boundary: { self.boundary() }, read: { try self.read($0) })
    }
}

// C52: the race as it happens: the boundary moved because another request
// stored the records, so the read starts from the new boundary.
@Test func aReleaseRaceReadsFromTheBoundaryTheOtherRequestLeft() async throws {
    let script = Script(boundaries: [1, 3], releasedFrom: [1])
    #expect(try await script.run()?.map(\.sequence) == [4, 5])
    #expect(script.readsFrom == [1, 3])
}

// C52: the other request stored everything this one was asked for.
@Test func aReleaseRaceWhoseRecordsAreAllStoredReadsNothing() async throws {
    let script = Script(boundaries: [1, 5], releasedFrom: [1])
    #expect(try await script.run() == nil)
    #expect(script.readsFrom == [1])
}

// C52: each retry needs the boundary to have moved; a busy store can race
// more than once, and a boundary that stays put is a fault at once.
@Test func aReleaseRaceRetriesOnlyWhileTheBoundaryMoves() async throws {
    let busy = Script(boundaries: [1, 2, 3], releasedFrom: [1, 2])
    #expect(try await busy.run()?.map(\.sequence) == [4, 5])
    #expect(busy.readsFrom == [1, 2, 3])
    let stuck = Script(boundaries: [1, 2, 2], releasedFrom: [1, 2])
    await #expect(throws: ManagerError.journal("journal released past the ingested records")) {
        _ = try await stuck.run()
    }
    #expect(stuck.readsFrom == [1, 2, 2])
}

// W08C: an idle VM whose worker died is noticed without any request.
@Test func livenessReconcilesOnlyConfirmedWorkerLoss() async throws {
    let value = try await context("liveness")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("liveness"), expectedFilesystemDevice: 7))
    #expect(await value.manager.checkLiveness().isEmpty, "a live worker is left alone")
    await value.runtime.setLookup(.uncertain("probe failed"))
    #expect(await value.manager.checkLiveness().isEmpty)
    #expect(try await value.store.vm(id: "liveness").observedState == .running, "uncertainty changes nothing")
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"test\":\"gone\"}".utf8)))
    #expect(await value.manager.checkLiveness() == ["liveness"])
    #expect(try await value.store.vm(id: "liveness").observedState == .failed)
    #expect(try await value.store.run(id: "run-liveness").liveReservationBytes == 0)
}


// S01B2A: per-run network sessions owned by the manager.
private actor FakeNetwork: RunNetworkSessions {
    private(set) var log: [String] = []
    private var sessions: Set<String> = []
    private var failed: Set<String> = []
    var openError: RunNetworkError?
    var openDelay: Duration = .zero

    func setOpenError(_ value: RunNetworkError?) { openError = value }
    func setOpenDelay(_ value: Duration) { openDelay = value }
    func fail(_ runID: String) { failed.insert(runID) }
    func note(_ entry: String) { log.append(entry) }

    func open(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot) async throws
        -> RunNetworkAttachment? {
        log.append("open \(run.id)")
        if openDelay > .zero { try await Task.sleep(for: openDelay) }
        if let openError { throw openError }
        sessions.insert(run.id)
        let pipe = Pipe()
        return RunNetworkAttachment(packet: pipe.fileHandleForReading,
                                    policyDigest: "sha256:" + String(repeating: "a", count: 64),
                                    publishedJSON: "[]")
    }
    func close(runID: String) async {
        log.append("close \(runID)"); sessions.remove(runID); failed.remove(runID)
    }
    func failedRuns() async -> [String] { Array(failed) }
    func hasSession(runID: String) async -> Bool { sessions.contains(runID) && !failed.contains(runID) }

    /// C09F1: when enabled, a rebuilt session with a new digest.
    var reopens = false
    func setReopens(_ value: Bool) { reopens = value }
    func reopen(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
                publishedJSON: String) async throws -> RunNetworkAttachment? {
        log.append("reopen \(run.id) \(publishedJSON)")
        guard reopens else { return nil }
        sessions.insert(run.id)
        return RunNetworkAttachment(packet: Pipe().fileHandleForReading,
                                    policyDigest: "sha256:" + String(repeating: "b", count: 64),
                                    publishedJSON: "[]")
    }
}

// C09F1: a restarted manager rebuilds a lost network once; a refusal degrades.
@Test func aRestartedManagerRebuildsTheLostNetworkOnce() async throws {
    for refused in [false, true] {
        let id = refused ? "net-rebuild-refused" : "net-rebuild"
        let value = try await context(id, network: FakeNetwork())
        defer { try? FileManager.default.removeItem(at: value.root) }
        _ = try await value.manager.start(ManagerStartRequest(run: runRequest(id), expectedFilesystemDevice: 7))
        let restarted = FakeNetwork()
        await restarted.setReopens(true)
        await value.control.setReattachSucceeds(!refused)
        let admission = try ResourceAdmissionController(
            store: value.store, root: value.root, sampler: FixedSampler(), budget: testBudget())
        let second = LifecycleManager(
            store: value.store, admission: admission, runtime: value.runtime, control: value.control,
            journal: FakeJournal(records: records(["starting", "ready"])),
            configuration: ManagerConfiguration(readinessAttempts: 2, readinessPollNanoseconds: 1),
            network: restarted)
        let degraded = await second.checkNetwork().map(\.runID)
        let record = try await value.store.runNetwork(runID: "run-\(id)")
        if refused {
            #expect(degraded == ["run-\(id)"])
            #expect(try await value.store.vm(id: id).observedState == .degraded)
            let log = await restarted.log
            #expect(log.first == "reopen run-\(id) []" && log.dropFirst().allSatisfy { $0 == "close run-\(id)" }
                    && log.count >= 2, "the new session is closed (close is idempotent)")
            #expect(record?.policyDigest == "sha256:" + String(repeating: "a", count: 64), "the record is unchanged")
        } else {
            #expect(degraded.isEmpty)
            #expect(try await value.store.vm(id: id).observedState == .running)
            #expect(await value.control.reattached == 1)
            #expect(record?.policyDigest == "sha256:" + String(repeating: "b", count: 64), "the record is replaced")
            #expect(await second.checkNetwork().isEmpty, "the rebuilt session is healthy")
        }
        // Once per manager: a later loss of the same run is not rebuilt again.
        await restarted.fail("run-\(id)")
        if !refused {
            #expect(await second.checkNetwork().map(\.runID) == ["run-\(id)"])
            #expect(await restarted.log.filter { $0.hasPrefix("reopen") }.count == 1)
        }
    }
}

@Test func networkSessionIsActivatedBeforeLaunchAndClosedAtTermination() async throws {
    let network = FakeNetwork()
    let value = try await context("net-order", network: network)
    defer { try? FileManager.default.removeItem(at: value.root) }
    await value.runtime.setOnLaunch { await network.note("launch") }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("net-order"), expectedFilesystemDevice: 7))
    #expect(await network.log == ["open run-net-order", "launch"], "listeners are bound before any worker exists")
    #expect(await value.runtime.launchedNetworkDigest == "sha256:" + String(repeating: "a", count: 64))
    let record = try await value.store.runNetwork(runID: "run-net-order")
    #expect(record?.policyDigest.hasPrefix("sha256:") == true && record?.publishedJSON == "[]")
    _ = try await value.manager.stop(ManagerStopRequest(vmID: "net-order", runID: "run-net-order", operationID: "stop-net"))
    #expect(try await value.store.vm(id: "net-order").observedState == .stopped)
    #expect(await network.log.last == "close run-net-order", "termination closes the session")
}

private func terminationEvidence(root: URL, runID: String) -> String {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_open_v2(root.appendingPathComponent("state.sqlite3").path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          sqlite3_prepare_v2(database, "SELECT termination_evidence FROM runs WHERE id=?", -1, &statement, nil) == SQLITE_OK,
          sqlite3_bind_text(statement, 1, runID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
          sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return "" }
    return String(cString: text)
}

@Test func networkRefusalFailsTheRunBeforeAnyWorker() async throws {
    for (id, error) in [("net-unavailable", RunNetworkError.unavailable("no network helper is configured")),
                        ("net-policy", RunNetworkError.policyInvalid(pointer: "/network/allow/0/cidr", reason: "overlaps"))] {
        let network = FakeNetwork()
        await network.setOpenError(error)
        let value = try await context(id, network: network)
        defer { try? FileManager.default.removeItem(at: value.root) }
        let vm = try await value.manager.start(ManagerStartRequest(run: runRequest(id), expectedFilesystemDevice: 7))
        #expect(vm.observedState == .failed)
        #expect(await value.runtime.launchCount == 0, "no worker is launched")
        #expect(try await value.store.operation(id: "start-\(id)").errorCode == error.code)
        #expect(try await value.store.runNetwork(runID: "run-\(id)") == nil)
        #expect(try await value.store.run(id: "run-\(id)").liveReservationBytes == 0)
        let evidence = terminationEvidence(root: value.root, runID: "run-\(id)")
        let expected = id == "net-policy" ? "/network/allow/0/cidr: overlaps" : "no network helper is configured"
        #expect(evidence.contains(expected), "the refusal's pointer and reason are recorded: \(evidence)")
    }
}

@Test func cancellationDuringNetworkOpenCancelsTheStart() async throws {
    let network = FakeNetwork()
    await network.setOpenDelay(.seconds(30))
    let value = try await context("net-cancel", network: network)
    defer { try? FileManager.default.removeItem(at: value.root) }
    let start = Task {
        try await value.manager.start(ManagerStartRequest(run: runRequest("net-cancel"), expectedFilesystemDevice: 7))
    }
    for _ in 0..<200 {
        if await network.log.contains("open run-net-cancel") { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    start.cancel()
    await #expect(throws: CancellationError.self) { try await start.value }
    #expect(try await value.store.operation(id: "start-net-cancel").state == .cancelled,
            "a cancelled open is a cancelled start, not a network failure")
    #expect(try await value.store.vm(id: "net-cancel").observedState == .stopped)
    #expect(await value.runtime.launchCount == 0)
    #expect(await network.log.contains("close run-net-cancel"))
    #expect(try await value.store.runNetwork(runID: "run-net-cancel") == nil)
}

@Test func lostNetworkSessionsDegradeTheRunAndCloseIt() async throws {
    let network = FakeNetwork()
    let value = try await context("net-lost", network: network)
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("net-lost"), expectedFilesystemDevice: 7))
    #expect(await value.manager.checkNetwork().isEmpty, "a healthy session changes nothing")
    await network.fail("run-net-lost")
    let degraded = await value.manager.checkNetwork()
    #expect(degraded.map(\.runID) == ["run-net-lost"])
    #expect(try await value.store.vm(id: "net-lost").observedState == .degraded)
    #expect(await network.log.last == "close run-net-lost", "the failed session is closed, releasing listeners")

    // A manager restart: the run had a session; the new manager has none.
    let restarted = FakeNetwork()
    let other = try await context("net-restart", network: network)
    defer { try? FileManager.default.removeItem(at: other.root) }
    _ = try await other.manager.start(ManagerStartRequest(run: runRequest("net-restart"), expectedFilesystemDevice: 7))
    let admission = try ResourceAdmissionController(
        store: other.store, root: other.root, sampler: FixedSampler(), budget: testBudget())
    let second = LifecycleManager(
        store: other.store, admission: admission, runtime: other.runtime, control: other.control,
        journal: FakeJournal(records: records(["starting", "ready"])),
        configuration: ManagerConfiguration(readinessAttempts: 2, readinessPollNanoseconds: 1),
        network: restarted)
    #expect(await second.checkNetwork().map(\.runID) == ["run-net-restart"])
    #expect(try await other.store.vm(id: "net-restart").observedState == .degraded)
}

@Test func workerLossClosesTheNetworkSession() async throws {
    let network = FakeNetwork()
    let value = try await context("net-worker", network: network)
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("net-worker"), expectedFilesystemDevice: 7))
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"test\":\"gone\"}".utf8)))
    #expect(await value.manager.checkLiveness() == ["net-worker"])
    #expect(await network.log.last == "close run-net-worker")
}

@Test func runNetworkRecordsOnlyLiveRunsOnce() async throws {
    let value = try await context("net-record")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("net-record"), expectedFilesystemDevice: 7))
    let record = RunNetworkRecord(runID: "run-net-record", policyDigest: "sha256:" + String(repeating: "b", count: 64),
                                  publishedJSON: "[]", attachedAt: fixedTime)
    try await value.store.recordRunNetwork(record)
    #expect(try await value.store.runNetwork(runID: "run-net-record") == record)
    await #expect(throws: (any Error).self) { try await value.store.recordRunNetwork(record) }
    await #expect(throws: (any Error).self) {
        try await value.store.recordRunNetwork(RunNetworkRecord(
            runID: "run-net-record", policyDigest: "md5:x", publishedJSON: "[]", attachedAt: fixedTime))
    }
}

// W10E: each confirmed termination runs the finalizer once; an unknown one does not.
@Test func confirmedTerminationsRunTheFinalizerOnce() async throws {
    let value = try await context("finalizer", status: .degraded)
    defer { try? FileManager.default.removeItem(at: value.root) }
    final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var ids: [String] = []
        func add(_ id: String) { lock.withLock { ids.append(id) } }
        var all: [String] { lock.withLock { ids } }
    }
    let calls = Calls()
    await value.manager.installRunFinalizer { calls.add($0) }
    let uncertain = try await value.manager.start(ManagerStartRequest(
        run: runRequest("finalizer"), expectedFilesystemDevice: 7))
    #expect(uncertain.observedState == .terminationUnknown)
    #expect(calls.all.isEmpty)
    let stopped = try await value.manager.stop(ManagerStopRequest(
        vmID: "finalizer", runID: "run-finalizer", operationID: "stop-finalizer"))
    #expect(stopped.observedState == .stopped)
    #expect(calls.all == ["run-finalizer"])
}


// MARK: S04A2A: worker loss

// F1: a worker that dies while its VM boots leaves it TerminationUnknown; the
// live manager resolves it once the worker is confirmed gone, not before.
@Test func aWorkerLostWhileItsVMBootsIsResolvedWithoutARestart() async throws {
    let value = try await context("boot-loss")
    defer { try? FileManager.default.removeItem(at: value.root) }
    await value.control.setStatusError(ManagerError.control("connection refused"))
    let started = try await value.manager.start(ManagerStartRequest(
        run: runRequest("boot-loss"), expectedFilesystemDevice: 7))
    #expect(started.observedState == .terminationUnknown)
    #expect(await value.manager.checkLiveness().isEmpty, "a worker still found is left alone")
    await value.runtime.setLookup(.uncertain("probe failed"))
    #expect(await value.manager.checkLiveness().isEmpty, "uncertainty changes nothing")
    #expect(try await value.store.vm(id: "boot-loss").observedState == .terminationUnknown)
    #expect(try await value.store.run(id: "run-boot-loss").liveReservationBytes == 210, "authority is kept")
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"test\":\"gone\"}".utf8)))
    #expect(await value.manager.checkLiveness() == ["boot-loss"])
    #expect(try await value.store.vm(id: "boot-loss").observedState == .failed)
    #expect(try await value.store.run(id: "run-boot-loss").liveReservationBytes == 0)
    #expect(try await value.store.latestFailure(vmID: "boot-loss")?.code == "WORKER_LOST")
}

private func execRequest(_ argument: String) -> (Data, String) {
    let request = Data("{\"argv\":[\"\(argument)\"]}".utf8)
    return (request, SHA256.hash(data: request).map { String(format: "%02x", $0) }.joined())
}

private func acceptExec(_ value: Context, vmID: String, id: String, argument: String) async throws {
    let (request, digest) = execRequest(argument)
    _ = try await value.store.beginExecution(ExecutionAcceptance(
        id: id, vmID: vmID, runID: "run-\(vmID)", operationID: UUID().uuidString.lowercased(),
        kind: .exec, canonicalRequest: request, requestDigest: digest,
        createdAt: fixedTime, readyGuestChannel: true))
}

private func event(_ sequence: Int64, _ type: String, _ fields: [String: String]) -> WorkerEventInput {
    WorkerEventInput(
        sequence: sequence, type: type,
        metadata: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
        receivedAt: fixedTime)
}

// F2: what the worker journaled before it died is applied before its loss is
// recorded; only what is still unfinished is marked lost.
@Test func aResultTheLostWorkerJournaledIsKept() async throws {
    let done = UUID().uuidString.lowercased(), cut = UUID().uuidString.lowercased()
    let doneDigest = execRequest("/bin/done").1, cutDigest = execRequest("/bin/cut").1
    // Past the worker's last answer (high-water 2): `done` started and
    // finished, `cut` was only received.
    let value = try await context("kept", afterEnd: [
        event(3, "execution-intent", ["executionId": done, "requestDigest": doneDigest, "kind": "exec"]),
        event(4, "execution-started", ["executionId": done, "requestDigest": doneDigest, "observedAt": fixedTime]),
        event(5, "execution-intent", ["executionId": cut, "requestDigest": cutDigest, "kind": "exec"]),
        event(6, "execution-result", [
            "executionId": done, "requestDigest": doneDigest, "state": "completed", "reason": "exited",
            "exitCode": "0", "signal": "null", "observedAt": fixedTime]),
    ])
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("kept"), expectedFilesystemDevice: 7))
    try await acceptExec(value, vmID: "kept", id: done, argument: "/bin/done")
    try await acceptExec(value, vmID: "kept", id: cut, argument: "/bin/cut")
    await value.runtime.setJournalURL(value.root.appendingPathComponent("journal.jsonl"))
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"test\":\"gone\"}".utf8)))
    #expect(await value.manager.checkLiveness() == ["kept"])
    let kept = try await value.store.execution(id: done)
    #expect(kept.state == .completed && kept.reason == .exited && kept.exitCode == 0)
    let lost = try await value.store.execution(id: cut)
    #expect(lost.state == .failed && lost.reason == .lost)
    #expect(try await value.store.run(id: "run-kept").lastIngestedSequence == 6)
    #expect(try await value.store.latestFailure(vmID: "kept")?.code == "WORKER_LOST")
}

// F5: a stop whose worker was lost on the way ends Stopped, as asked, once
// the worker is confirmed gone; and so does one whose worker is found stopped.
@Test func aStopThatLosesItsWorkerEndsStopped() async throws {
    let value = try await context("stop-loss")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("stop-loss"), expectedFilesystemDevice: 7))
    await value.control.setStopError(ManagerError.control("connection reset"))
    let stopping = try await value.manager.stop(ManagerStopRequest(
        vmID: "stop-loss", runID: "run-stop-loss", operationID: "stop-stop-loss"))
    #expect(stopping.observedState == .terminationUnknown)
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"test\":\"gone\"}".utf8)))
    #expect(await value.manager.checkLiveness() == ["stop-loss"])
    #expect(try await value.store.vm(id: "stop-loss").observedState == .stopped)
    #expect(try await value.store.run(id: "run-stop-loss").liveReservationBytes == 0)

    let found = try await context("stop-found")
    defer { try? FileManager.default.removeItem(at: found.root) }
    _ = try await found.manager.start(ManagerStartRequest(run: runRequest("stop-found"), expectedFilesystemDevice: 7))
    await found.control.setStopError(ManagerError.control("receive timeout"))
    _ = try await found.manager.stop(ManagerStopRequest(
        vmID: "stop-found", runID: "run-stop-found", operationID: "stop-stop-found"))
    #expect(try await found.store.vm(id: "stop-found").observedState == .terminationUnknown)
    await found.control.setStatus(response(run: "run-stop-found", worker: "worker-stop-found", phase: .stopped, highWater: 2))
    _ = await found.manager.recover()
    #expect(try await found.store.vm(id: "stop-found").observedState == .stopped, "not WORKER_STOPPED_UNEXPECTEDLY")
}

// F6: within one second, the decided failure is shown, not the uncertainty
// it resolved, even when the uncertain one is the user's own operation.
@Test func aDecidedFailureOutranksTheUncertaintyItResolved() async throws {
    let value = try await context("ranked")
    defer { try? FileManager.default.removeItem(at: value.root) }
    await value.control.setStatusError(ManagerError.control("connection refused"))
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("ranked"), expectedFilesystemDevice: 7))
    await value.runtime.setLookup(.confirmedAbsent(evidence: Data("{\"test\":\"gone\"}".utf8)))
    #expect(await value.manager.checkLiveness() == ["ranked"])
    // As in the daemon: the failed start is the user's `vm.start`, and the
    // reconcile finished in the same second.
    var database: OpaquePointer?
    #expect(sqlite3_open_v2(value.root.appendingPathComponent("state.sqlite3").path, &database,
                            SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
    defer { sqlite3_close(database) }
    let sql = """
        UPDATE operations SET kind='vm.start', completed_at='2027-01-01T00:00:00.900Z' WHERE id='start-ranked';
        UPDATE operations SET completed_at='2027-01-01T00:00:00Z' WHERE kind='reconcile' AND vm_id='ranked';
        """
    #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    #expect(try await value.store.latestFailure(vmID: "ranked")?.code == "WORKER_LOST")
}

// MARK: C46: a run's executions end with it, even when its journal can't be read

private func terminationEvidence(_ value: Context, runID: String) -> String? {
    var database: OpaquePointer?
    guard sqlite3_open_v2(value.root.appendingPathComponent("state.sqlite3").path, &database,
                          SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT termination_evidence FROM runs WHERE id=?;",
                             -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, runID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(statement) == SQLITE_ROW,
          let text = sqlite3_column_text(statement, 0) else { return nil }
    return String(cString: text)
}

// #451: the worker answered `stopped`, but its journal can't be read (it
// claims a record it doesn't have). The stop is confirmed, not left
// TerminationUnknown, and the execution the store never got a result for
// ends lost (#422).
@Test func aStoppedWorkerWhoseJournalCantBeReadEndsStoppedAndItsExecutionsLost() async throws {
    let value = try await context("unread")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("unread"), expectedFilesystemDevice: 7))
    let exec = UUID().uuidString.lowercased()
    try await acceptExec(value, vmID: "unread", id: exec, argument: "/bin/inflight")
    await value.control.setStop(response(
        run: "run-unread", worker: "worker-unread", phase: .stopped, highWater: 3))
    let stopped = try await value.manager.stop(ManagerStopRequest(
        vmID: "unread", runID: "run-unread", operationID: "stop-unread"))
    #expect(stopped.observedState == .stopped)
    #expect(try await value.store.operation(id: "stop-unread").state == .succeeded)
    #expect(try await value.store.run(id: "run-unread").liveReservationBytes == 0)
    let lost = try await value.store.execution(id: exec)
    #expect(lost.state == .failed && lost.reason == .lost && lost.exitCode == nil)
    let evidence = terminationEvidence(value, runID: "run-unread") ?? ""
    #expect(evidence.contains("journal unreadable"), "\(evidence)")
    #expect(evidence.contains("\"phase\":\"stopped\""))
}

// The same journal with an answer that isn't `stopped` proves nothing about
// the worker: the stop stays unknown, as before, and the execution open.
@Test func anUnreadableJournalWithoutAStoppedAnswerStaysUnknown() async throws {
    let value = try await context("unread-live")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("unread-live"), expectedFilesystemDevice: 7))
    let exec = UUID().uuidString.lowercased()
    try await acceptExec(value, vmID: "unread-live", id: exec, argument: "/bin/inflight")
    await value.control.setStop(response(
        run: "run-unread-live", worker: "worker-unread-live", phase: .stopping, highWater: 3))
    let unknown = try await value.manager.stop(ManagerStopRequest(
        vmID: "unread-live", runID: "run-unread-live", operationID: "stop-unread-live"))
    #expect(unknown.observedState == .terminationUnknown)
    #expect(try await value.store.execution(id: exec).state == .pending)
    #expect(try await value.store.run(id: "run-unread-live").terminationConfirmedAt == nil)
}

// #453 review, finding 1: a store error while ingesting a `stopped` answer
// (here a gap: sequence 4 after 2) says nothing about the journal. The stop
// stays unknown, to be confirmed again, and the execution stays open: a
// store fault never ends it lost.
@Test func aStoreErrorOnAStoppedAnswerIsNotAnUnreadableJournal() async throws {
    let gapped = records(["starting", "ready"]) + [WorkerEventInput(
        sequence: 4, type: "ready", metadata: Data("{}".utf8), receivedAt: fixedTime)]
    let value = try await context("store-error", journalRecords: gapped)
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("store-error"), expectedFilesystemDevice: 7))
    let exec = UUID().uuidString.lowercased()
    try await acceptExec(value, vmID: "store-error", id: exec, argument: "/bin/inflight")
    await value.control.setStop(response(
        run: "run-store-error", worker: "worker-store-error", phase: .stopped, highWater: 4))
    let unknown = try await value.manager.stop(ManagerStopRequest(
        vmID: "store-error", runID: "run-store-error", operationID: "stop-store-error"))
    #expect(unknown.observedState == .terminationUnknown)
    #expect(try await value.store.execution(id: exec).state == .pending)
    #expect(try await value.store.run(id: "run-store-error").terminationConfirmedAt == nil)
    #expect(try await value.store.latestFailure(vmID: "store-error")?.code == "STOP_CONTROL_UNKNOWN")
}

// #422: a normal stop whose worker answers without the execution's result
// closes it lost; before C46 it stayed running for good.
@Test func aNormalStopClosesAnExecutionTheWorkerNeverFinished() async throws {
    let value = try await context("normal-stop")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("normal-stop"), expectedFilesystemDevice: 7))
    let exec = UUID().uuidString.lowercased()
    try await acceptExec(value, vmID: "normal-stop", id: exec, argument: "/bin/open")
    let stopped = try await value.manager.stop(ManagerStopRequest(
        vmID: "normal-stop", runID: "run-normal-stop", operationID: "stop-normal-stop"))
    #expect(stopped.observedState == .stopped)
    let closed = try await value.store.execution(id: exec)
    #expect(closed.state == .failed && closed.reason == .lost)
    #expect(try await value.store.nonterminalExecutions(runID: "run-normal-stop").isEmpty)
    let evidence = terminationEvidence(value, runID: "run-normal-stop") ?? ""
    #expect(!evidence.contains("journal unreadable"), "\(evidence)")
}

// #422: the manager's startup repair, through LifecycleManager.
@Test func theManagerClosesExecutionsEarlierManagersLeftOpen() async throws {
    let value = try await context("left-open")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("left-open"), expectedFilesystemDevice: 7))
    let exec = UUID().uuidString.lowercased()
    try await acceptExec(value, vmID: "left-open", id: exec, argument: "/bin/left")
    _ = try await value.store.beginStop(LifecycleOperationRequest(
        id: "old-stop", vmID: "left-open", runID: "run-left-open",
        kind: "stop", createdAt: fixedTime))
    try await value.store.confirmTermination(
        runID: "run-left-open", at: fixedTime, evidence: Data("{}".utf8), operationID: "old-stop")
    #expect(try await value.manager.closeExecutionsOfEndedRuns() == 1)
    #expect(try await value.store.execution(id: exec).reason == .lost)
    #expect(try await value.manager.closeExecutionsOfEndedRuns() == 0)
}

// Only a `stopped` answer outweighs an unreadable journal: a worker found
// `ready` at recovery, with a journal that can't be read, is still
// uncertain, as before C46; nothing is confirmed or closed.
@Test func aReadyWorkerWhoseJournalCantBeReadStaysUncertainAtRecovery() async throws {
    let value = try await context("unread-ready")
    defer { try? FileManager.default.removeItem(at: value.root) }
    _ = try await value.manager.start(ManagerStartRequest(run: runRequest("unread-ready"), expectedFilesystemDevice: 7))
    let exec = UUID().uuidString.lowercased()
    try await acceptExec(value, vmID: "unread-ready", id: exec, argument: "/bin/inflight")
    await value.control.setStatus(response(
        run: "run-unread-ready", worker: "worker-unread-ready", phase: .ready, highWater: 3))
    _ = await value.manager.recover()
    #expect(try await value.store.vm(id: "unread-ready").observedState == .terminationUnknown)
    #expect(try await value.store.run(id: "run-unread-ready").terminationConfirmedAt == nil)
    #expect(try await value.store.execution(id: exec).state == .pending)
}
