import KoalaSystem
import Foundation
import Testing
@_spi(Testing) @testable import KoalaWorker

private func temporary(_ name: String) throws -> URL {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("koala-worker-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root.appendingPathComponent(name)
}

private func privateFile(_ url: URL, data: Data) throws {
    guard FileManager.default.createFile(
        atPath: url.path, contents: data,
        attributes: [.posixPermissions: 0o600]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
}

private func bootstrap(runtime: String = "sha256:" + String(repeating: "1", count: 64)) -> WorkerBootstrap {
    WorkerBootstrap(
        vmId: "vm-1", runId: "run-1", workerInstanceId: "worker-1",
        specGeneration: 1, runtimeDigest: runtime,
        descriptors: [
            "bootstrap-manifest": 3, "auth-secret": 4, "serial-output": 5,
            "event-output": 6, "control-listener": 7, "execution-listener": 9,
            "stream-listener": 10,
        ])
}

private func plan(runtime: String = "sha256:" + String(repeating: "1", count: 64)) -> WorkerLaunchPlan {
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    return WorkerLaunchPlan(
        profile: .lean, runtimeDigest: runtime, kernelPath: "/tmp/kernel",
        kernelIdentity: identity,
        initialFilesystemPath: "/tmp/init", initialFilesystemIdentity: identity,
        rootFilesystemPath: "/tmp/root", rootFilesystemIdentity: identity,
        writableFilesystemPath: "/tmp/writable", writableFilesystemIdentity: identity)
}

private actor FakeBackend: VirtualMachineBackend {
    enum Mode { case normal, observationFailure, readinessFailure, slowStop }
    let mode: Mode
    var state = "absent"
    var gracefulStopCount = 0
    init(_ mode: Mode = .normal) { self.mode = mode }

    func boot(
        plan: WorkerLaunchPlan, serialOutput: FileHandle,
        network: WorkerNetworkAttachment?
    ) async throws {
        try serialOutput.write(contentsOf: Data("early-kernel-output".utf8)); state = "running"
    }
    func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        if mode == .readinessFailure { throw WorkerError.backend("readiness timeout") }
    }
    func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        gracefulStopCount += 1
        if mode == .slowStop { try await Task.sleep(for: .milliseconds(50)) }
        state = "stopped"
    }
    func forceStop() async throws { state = "stopped" }
    func observedState() async throws -> String {
        if mode == .observationFailure { throw WorkerError.backend("observation unavailable") }
        return state
    }
    func stopCount() -> Int { gracefulStopCount }
    /// L07G3: the hypervisor process dies under the running machine.
    var hypervisorDied = false
    func killHypervisor() { hypervisorDied = true }
    /// C15: an execution's result the guest couldn't record.
    var unrecorded: String?
    func loseResult(_ execution: String) { unrecorded = execution }
}

extension FakeBackend: MachineExitObserving {
    func machineExited() async -> Bool { hypervisorDied }
    func unrecordedResult() async -> String? { unrecorded }
}

private actor RevocationFlag {
    private(set) var revoked = false
    func mark() { revoked = true }
}

private actor AbsentBackend: VirtualMachineBackend {
    func boot(
        plan: WorkerLaunchPlan, serialOutput: FileHandle,
        network: WorkerNetworkAttachment?
    ) async throws { throw WorkerError.invalidPlan("preflight rejected") }
    func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws {}
    func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        throw WorkerError.invalidPhase("absent")
    }
    func forceStop() async throws { throw WorkerError.invalidPhase("absent") }
    func observedState() async throws -> String { "absent" }
}

@Test func serialRingRetainsTailAndCountsFlood() {
    let ring = BoundedSerialRing(capacity: 8)
    ring.append(Data("012345".utf8)); ring.append(Data("6789".utf8))
    let snapshot = ring.snapshot
    #expect(String(decoding: snapshot.data, as: UTF8.self) == "23456789")
    #expect(snapshot.discardedBytes == 2)
}

@Test func reconnectProofBindsRunOperationAndRejectsReplay() throws {
    let auth = try ReconnectAuthenticator(secret: Data(repeating: 7, count: 32), runID: "run-1")
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerControlRequest(
        operation: "status", runId: "run-1", nonce: nonce,
        proof: auth.proof(operation: "status", nonce: nonce))
    try auth.authenticate(request)
    #expect(throws: WorkerError.replayedNonce) { try auth.authenticate(request) }
    let other = ReconnectAuthenticator.makeNonce()
    let forged = WorkerControlRequest(
        operation: "stop", runId: "run-1", nonce: other,
        proof: auth.proof(operation: "status", nonce: other))
    #expect(throws: WorkerError.authenticationFailed) { try auth.authenticate(forged) }
}

@Test func journalReopensOnlyContiguousBoundPrefix() throws {
    let url = try temporary("events.jsonl")
    var journal: WorkerJournal? = try WorkerJournal(url: url, runID: "run-1", workerID: "worker-1")
    try journal?.append(kind: "starting", durable: true)
    try journal?.append(kind: "ready", durable: true)
    #expect(journal?.highWater == 2); journal = nil
    let reopened = try WorkerJournal(url: url, runID: "run-1", workerID: "worker-1")
    #expect(reopened.highWater == 2)
}

@Test func journalRejectsIncompleteTail() throws {
    let url = try temporary("truncated.jsonl")
    try Data("{\"schemaVersion\":1}".utf8).write(to: url)
    #expect(throws: WorkerError.self) {
        _ = try WorkerJournal(url: url, runID: "run-1", workerID: "worker-1")
    }
}

@Test func workerRecordsConfirmedAndUncertainTermination() async throws {
    let firstJournal = try temporary("first.jsonl")
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: firstJournal,
        backend: FakeBackend())
    let ready = try await worker.start()
    #expect(ready.phase == .ready)
    #expect(String(decoding: ready.serialTail, as: UTF8.self).contains("early-kernel"))
    let stopped = await worker.stop(force: false)
    #expect(stopped.confirmed && stopped.observedState == "stopped")

    let secondJournal = try temporary("second.jsonl")
    let uncertain = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: secondJournal,
        backend: FakeBackend(.observationFailure))
    _ = try await uncertain.start()
    let evidence = await uncertain.stop(force: true)
    #expect(!evidence.confirmed)
    #expect(await uncertain.observation().phase == .terminationUnknown)
}

/// L07G3: a machine that exits on its own (its hypervisor killed) is noticed
/// only while ready, journalled once, and cleaned up with a forced stop.
@Test func aMachineThatExitsOnItsOwnIsJournalledAndStoppedOnce() async throws {
    let journalURL = try temporary("machine-exited.jsonl")
    let backend = FakeBackend()
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: journalURL, backend: backend)
    _ = try await worker.start()
    #expect(await worker.checkMachineExited() == false, "a running machine is not reported")
    await backend.killHypervisor()
    #expect(await worker.checkMachineExited())
    #expect(await worker.checkMachineExited() == false, "reported once: the worker is no longer ready")
    let text = try String(contentsOf: journalURL, encoding: .utf8)
    #expect(text.components(separatedBy: "\"kind\":\"machine-exited\"").count - 1 == 1)
    #expect(text.range(of: "machine-exited")!.lowerBound < text.range(of: "\"kind\":\"stopping\"")!.lowerBound)
    #expect(text.contains("\"forced\":\"true\""))
}

/// C15: an execution whose result the guest couldn't record stops the VM
/// (the manager then records it lost): journalled once with its ID, before
/// a forced stop; only while ready.
@Test func aResultTheGuestCouldNotRecordStopsTheVMOnce() async throws {
    let journalURL = try temporary("result-unrecorded.jsonl")
    let backend = FakeBackend()
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: journalURL, backend: backend)
    #expect(await worker.checkUnrecordedResult() == false, "not before the VM is ready")
    _ = try await worker.start()
    #expect(await worker.checkUnrecordedResult() == false, "every result recorded: nothing to do")
    await backend.loseResult("execution-1")
    #expect(await worker.checkUnrecordedResult())
    #expect(await worker.observation().phase == .stopped)
    #expect(try await backend.observedState() == "stopped")
    #expect(await worker.checkUnrecordedResult() == false, "reported once: the worker is no longer ready")
    let text = try String(contentsOf: journalURL, encoding: .utf8)
    #expect(text.components(separatedBy: "\"kind\":\"execution-result-unrecorded\"").count - 1 == 1)
    #expect(text.contains("\"executionId\":\"execution-1\""))
    #expect(text.range(of: "execution-result-unrecorded")!.lowerBound < text.range(of: "\"kind\":\"stopping\"")!.lowerBound)
    #expect(text.contains("\"forced\":\"true\""))
}

@Test func concurrentStopRequestsCoalesceOneTeardown() async throws {
    let journalURL = try temporary("coalesced-stop.jsonl")
    let backend = FakeBackend(.slowStop)
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: journalURL,
        backend: backend)
    _ = try await worker.start()
    async let first = worker.stop(force: false)
    async let second = worker.stop(force: false)
    let values = await [first, second]
    #expect(values[0] == values[1])
    #expect(await backend.stopCount() == 1)
    let text = try String(contentsOf: journalURL, encoding: .utf8)
    #expect(text.components(separatedBy: "\"kind\":\"stopping\"").count - 1 == 1)
    #expect(text.components(separatedBy: "\"kind\":\"stopped\"").count - 1 == 1)
}

@Test func readinessFailureForcesConfirmedCleanupWithoutReady() async throws {
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("timeout.jsonl"),
        backend: FakeBackend(.readinessFailure))
    await #expect(throws: WorkerError.self) { try await worker.start() }
    let observation = await worker.observation()
    #expect(observation.phase == .stopped)
    #expect(observation.termination?.confirmed == true)
}

@Test func preflightFailureConfirmsBackendRemainedAbsent() async throws {
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("preflight.jsonl"),
        backend: AbsentBackend())
    await #expect(throws: WorkerError.self) { try await worker.start() }
    let observation = await worker.observation()
    #expect(observation.phase == .stopped)
    #expect(observation.termination?.confirmed == true)
    #expect(observation.termination?.observedState == "absent")
}

@Test func bootstrapRejectsRuntimeAndDescriptorMismatch() throws {
    let journal = try temporary("mismatch.jsonl")
    #expect(throws: WorkerError.self) {
        _ = try ProductionVZWorker(
            bootstrap: bootstrap(runtime: "sha256:" + String(repeating: "2", count: 64)),
            plan: plan(), journalURL: journal, backend: FakeBackend())
    }
    let missingExecutionListener = WorkerBootstrap(
        vmId: "vm-1", runId: "run-1", workerInstanceId: "worker-1",
        specGeneration: 1,
        runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        descriptors: [
            "bootstrap-manifest": 3, "auth-secret": 4, "serial-output": 5,
            "event-output": 6, "control-listener": 7,
        ])
    #expect(throws: WorkerError.self) {
        _ = try ProductionVZWorker(
            bootstrap: missingExecutionListener, plan: plan(),
            journalURL: try temporary("missing-execution-listener.jsonl"),
            backend: FakeBackend())
    }
}

@Test func controlEndpointStrictlyAuthenticatesReconnectAndBindsResponse() async throws {
    let secret = Data(repeating: 4, count: 32)
    let client = try ReconnectAuthenticator(secret: secret, runID: "run-1")
    let serverAuth = try ReconnectAuthenticator(secret: secret, runID: "run-1")
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("control.jsonl"),
        backend: FakeBackend())
    _ = try await worker.start()
    let endpoint = WorkerControlEndpoint(worker: worker, authenticator: serverAuth)
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerControlRequest(
        operation: "status", runId: "run-1", nonce: nonce,
        proof: client.proof(operation: "status", nonce: nonce))
    let encoded = try JSONEncoder().encode(request)
    let response = try JSONDecoder().decode(
        WorkerControlResponse.self, from: await endpoint.handle(encoded))
    #expect(response.phase == .ready)
    #expect(response.nonce == nonce)
    #expect(client.verifyResponse(response, nonce: nonce))
    await #expect(throws: WorkerError.replayedNonce) { try await endpoint.handle(encoded) }
    let duplicate = Data("{\"schemaVersion\":1,\"schemaVersion\":1}".utf8)
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.handle(duplicate)
    }
    _ = await worker.stop(force: true)
}

@Test func launchPlanRejectsUnapprovedAdapterIdentity() throws {
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    let invalid = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: "/tmp/kernel", kernelIdentity: identity,
        initialFilesystemPath: "/tmp/init", initialFilesystemIdentity: identity,
        rootFilesystemPath: "/tmp/root", rootFilesystemIdentity: identity,
        writableFilesystemPath: "/tmp/writable", writableFilesystemIdentity: identity,
        adapterCommit: String(repeating: "0", count: 40))
    #expect(throws: WorkerError.self) {
        _ = try ProductionVZWorker(
            bootstrap: bootstrap(), plan: invalid,
            journalURL: try temporary("adapter.jsonl"), backend: FakeBackend())
    }
}

@Test func launchPlanRejectsMismatchedRuntimeProfile() throws {
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    let invalid = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: "/tmp/kernel", kernelIdentity: identity,
        initialFilesystemPath: "/tmp/init", initialFilesystemIdentity: identity,
        rootFilesystemPath: "/tmp/root", rootFilesystemIdentity: identity,
        writableFilesystemPath: "/tmp/writable", writableFilesystemIdentity: identity,
        runtimeProfile: .full)
    #expect(throws: WorkerError.self) {
        _ = try ProductionVZWorker(
            bootstrap: bootstrap(), plan: invalid,
            journalURL: try temporary("profile.jsonl"), backend: FakeBackend())
    }
}

@Test func networkRequiresActivationAndIsRevokedBeforeConfirmedStop() async throws {
    let inactiveWorker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("inactive.jsonl"),
        backend: FakeBackend())
    let inactive = WorkerNetworkAttachment(
        fileHandle: FileHandle(fileDescriptor: dup(STDIN_FILENO), closeOnDealloc: true),
        activated: false)
    await #expect(throws: WorkerError.self) { try await inactiveWorker.start(network: inactive) }

    let flag = RevocationFlag()
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("active.jsonl"),
        backend: FakeBackend())
    let active = WorkerNetworkAttachment(
        fileHandle: FileHandle(fileDescriptor: dup(STDIN_FILENO), closeOnDealloc: true),
        activated: true, revoke: { await flag.mark() })
    _ = try await worker.start(network: active)
    let stopped = await worker.stop(force: true)
    #expect(stopped.confirmed)
    #expect(await flag.revoked)
    #expect(await worker.observation().helperStatus == .stopped)
}

/// L12B (#226): a backend whose network rebuild fails with any error.
private actor ReattachFailingBackend: VirtualMachineBackend, NetworkReattaching {
    struct Unexpected: Error {}
    let failure: any Error
    var state = "absent"
    init(_ failure: any Error) { self.failure = failure }
    func boot(plan: WorkerLaunchPlan, serialOutput: FileHandle, network: WorkerNetworkAttachment?) async throws {
        state = "running"
    }
    func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws {}
    func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws { state = "stopped" }
    func forceStop() async throws { state = "stopped" }
    func observedState() async throws -> String { state }
    func reattachNetwork(fileHandle: FileHandle) async throws { throw failure }
}

// L12B (#226): the worker's control loop ends the worker (and the VM) on an
// error that isn't a WorkerError. A failed network rebuild after a manager
// restart reaches it as a WorkerError, whatever the backend threw, and leaves
// the VM running on its old attachment.
@Test func aFailedNetworkRebuildIsAWorkerErrorAndTheVMKeepsRunning() async throws {
    for failure in [ReattachFailingBackend.Unexpected() as any Error,
                    WorkerError.backend("network reattach: the device refused the new socket")] {
        let flag = RevocationFlag()
        let worker = try ProductionVZWorker(
            bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("reattach.jsonl"),
            backend: ReattachFailingBackend(failure))
        let attachment = WorkerNetworkAttachment(
            fileHandle: FileHandle(fileDescriptor: dup(STDIN_FILENO), closeOnDealloc: true),
            activated: true, revoke: { await flag.mark() })
        _ = try await worker.start(network: attachment)
        var caught: (any Error)?
        do { try await worker.reattachNetwork(descriptor: dup(STDIN_FILENO)) } catch { caught = error }
        if let expected = failure as? WorkerError {
            #expect(caught as? WorkerError == expected, "a WorkerError passes unchanged")
        } else {
            #expect(caught as? WorkerError == .backend("network reattach: Unexpected"), "\(String(describing: caught))")
        }
        #expect(await worker.observation().phase == .ready)
        #expect(await flag.revoked == false, "the old attachment is kept")
        #expect(await worker.stop(force: true).confirmed)
    }
}

// L01C1: tests the VZ backend (macOS-only; the Cloud Hypervisor backend is L07).
#if canImport(Virtualization)
@Test func backendRejectsDuplicateDiskRolesBeforeVZConstruction() async throws {
    let identity = WorkerFileIdentity(device: 1, inode: 1, sizeBytes: 1)
    let duplicate = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: "/tmp/same", kernelIdentity: identity,
        initialFilesystemPath: "/tmp/same", initialFilesystemIdentity: identity,
        rootFilesystemPath: "/tmp/root", rootFilesystemIdentity: identity,
        writableFilesystemPath: "/tmp/writable", writableFilesystemIdentity: identity)
    let backend = ContainerizationVZBackend()
    let pipe = Pipe()
    await #expect(throws: WorkerError.self) {
        try await backend.boot(
            plan: duplicate, serialOutput: pipe.fileHandleForWriting, network: nil)
    }
}
#endif

// L07A: the shared execution mapping, on both hosts.
@Test func productionExecutionMappingIsStructuredBoundedAndSignalSafe() throws {
    let observed = "2027-01-01T00:00:01.000Z"
    let id = "11111111-1111-4111-8111-111111111111"
    let spec = WorkerExecutionSpec(
        argv: ["/usr/bin/printf", "$(id)"],
        environment: ["Z": "last", "A": "first"], cwd: "/work",
        user: "1001:1002")
    let lean = try WorkerBackendChecks.executionConfiguration(
        executionID: id, profile: .lean, spec: spec)
    #expect(lean.arguments == [
        "/usr/local/sbin/koala-exec-status", "run", id, "1001", "1002", "/work",
        "2", "2", "A=first", "Z=last", "/usr/bin/printf", "$(id)",
    ])
    let full = try WorkerBackendChecks.executionConfiguration(
        executionID: id, profile: .full, spec: spec)
    #expect(full.arguments.prefix(7) == [
        "/bin/busybox", "chroot", "/host", "/usr/local/sbin/koala-host-exec", "client-v4", "0", id,
    ])
    #expect(full.arguments.suffix(2) == ["/usr/bin/printf", "$(id)"])
    let isolated = try WorkerBackendChecks.executionConfiguration(
        executionID: id, profile: .lean, spec: spec,
        controlFilesystemMounted: true)
    #expect(isolated.arguments.first ==
        "/run/koala-control/usr/local/sbin/koala-exec-status")
    #expect(try WorkerBackendChecks.parseGuestResult(
        Data("v1 exit 137\n".utf8), observedAt: observed) ==
        .exited(code: 137, observedAt: observed))
    #expect(try WorkerBackendChecks.parseGuestResult(
        Data("v1 signal 9\n".utf8), observedAt: observed) ==
        .signaled(signal: 9, observedAt: observed))
    #expect(try WorkerBackendChecks.parseGuestResult(
        Data("v1 start_failed 2\n".utf8), observedAt: observed) ==
        .startFailed(observedAt: observed, errno: 2))
    #expect(throws: WorkerError.self) {
        try WorkerBackendChecks.parseGuestResult(
            Data("v1 signal 137\n".utf8), observedAt: observed)
    }
    #expect(throws: WorkerError.self) {
        try WorkerBackendChecks.parseGuestResult(
            Data("v1 exit 0 trailing\n".utf8), observedAt: observed)
    }
    #expect(throws: WorkerError.self) {
        try WorkerBackendChecks.executionConfiguration(
            executionID: id, profile: .lean,
            spec: WorkerExecutionSpec(argv: ["/bin/true"], user: "root"))
    }
    let terminal = try WorkerBackendChecks.executionConfiguration(
        executionID: id, profile: .full,
        spec: WorkerExecutionSpec(argv: ["/bin/true"], terminal: true))
    #expect(terminal.terminal && terminal.stderr == nil)
    #expect(terminal.arguments[5] == "1" && terminal.arguments[6] == id)
}

// L07A: the shared launch-plan preflight, on both hosts.
@Test func backendRejectsAliasedOrIncompleteControlFilesystemBeforeVZ() async throws {
    let root = try temporary("control-root")
    let directory = root.deletingLastPathComponent()
    let kernel = directory.appendingPathComponent("control-kernel")
    let initial = directory.appendingPathComponent("control-init")
    let writable = directory.appendingPathComponent("control-writable")
    for url in [root, kernel, initial, writable] {
        try privateFile(url, data: Data("identity".utf8))
    }
    let rootIdentity = try WorkerFileIdentity.capture(path: root.path)
    let alias = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
        initialFilesystemPath: initial.path,
        initialFilesystemIdentity: try .capture(path: initial.path),
        rootFilesystemPath: root.path, rootFilesystemIdentity: rootIdentity,
        controlFilesystemPath: root.path, controlFilesystemIdentity: rootIdentity,
        writableFilesystemPath: writable.path,
        writableFilesystemIdentity: try .capture(path: writable.path))
    #expect(throws: WorkerError.self) { try WorkerBackendChecks.validatePlanFiles(alias) }

    let incomplete = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: alias.runtimeDigest,
        kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
        initialFilesystemPath: initial.path,
        initialFilesystemIdentity: try .capture(path: initial.path),
        rootFilesystemPath: root.path, rootFilesystemIdentity: rootIdentity,
        controlFilesystemPath: root.path,
        writableFilesystemPath: writable.path,
        writableFilesystemIdentity: try .capture(path: writable.path))
    #expect(throws: WorkerError.self) { try WorkerBackendChecks.validatePlanFiles(incomplete) }
}

// L07A: the shared launch-plan preflight, on both hosts.
@Test func backendRejectsFileIdentityReplacementBeforeVZConstruction() async throws {
    let kernel = try temporary("identity-kernel")
    let initial = kernel.deletingLastPathComponent().appendingPathComponent("identity-init")
    let root = kernel.deletingLastPathComponent().appendingPathComponent("identity-root")
    let writable = kernel.deletingLastPathComponent().appendingPathComponent("identity-writable")
    for url in [kernel, initial, root, writable] {
        try privateFile(url, data: Data("identity".utf8))
    }
    let plan = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
        initialFilesystemPath: initial.path,
        initialFilesystemIdentity: try .capture(path: initial.path),
        rootFilesystemPath: root.path,
        rootFilesystemIdentity: try .capture(path: root.path),
        writableFilesystemPath: writable.path,
        writableFilesystemIdentity: try .capture(path: writable.path))
    try FileManager.default.removeItem(at: writable)
    try privateFile(writable, data: Data("identity".utf8))
    do {
        try WorkerBackendChecks.validatePlanFiles(plan)
        Issue.record("identity-replaced file passed the preflight")
    } catch WorkerError.invalidPlan(let reason) {
        #expect(reason == "unsafe artifact")
    } catch {
        Issue.record("identity replacement returned the wrong error: \(error)")
    }
}

@Test func volumeLaunchPlanVersionAndPreflightRejectReservedOverlapAndAliases() async throws {
    let directory = try temporary("volume-plan").deletingLastPathComponent()
    let kernel = directory.appendingPathComponent("volume-kernel")
    let initial = directory.appendingPathComponent("volume-init")
    let root = directory.appendingPathComponent("volume-root")
    let writable = directory.appendingPathComponent("volume-writable")
    let first = directory.appendingPathComponent("volume-first")
    let second = directory.appendingPathComponent("volume-second")
    let alias = directory.appendingPathComponent("volume-alias")
    for url in [kernel, initial, root, writable, first, second] {
        try privateFile(url, data: Data("identity".utf8))
    }
    try FileManager.default.linkItem(at: first, to: alias)
    func volume(_ url: URL, _ destination: String) throws -> WorkerVolumeFilesystem {
        WorkerVolumeFilesystem(
            path: url.path, identity: try .capture(path: url.path),
            destination: destination, readOnly: false)
    }
    func launch(_ volumes: [WorkerVolumeFilesystem]) throws -> WorkerLaunchPlan {
        WorkerLaunchPlan(
            profile: .lean,
            runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: root.path,
            rootFilesystemIdentity: try .capture(path: root.path),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            volumeFilesystems: volumes)
    }

    let versioned = try launch([volume(first, "/data")])
    #expect(versioned.schemaVersion == 3)
    #expect(try JSONDecoder().decode(
        WorkerLaunchPlan.self, from: JSONEncoder().encode(versioned)) == versioned)
    #expect(plan().schemaVersion == 2 && plan().volumeFilesystems == nil)

    // L07A: the shared preflight, on both hosts.
    for invalid in [
        try launch([volume(first, "/run/koala-control/cache")]),
        try launch([volume(first, "/data"), volume(second, "/data/cache")]),
        try launch([WorkerVolumeFilesystem(
            path: root.path, identity: try .capture(path: root.path),
            destination: "/data", readOnly: false)]),
        try launch([volume(first, "/data"), volume(alias, "/cache")]),
    ] {
        #expect(throws: WorkerError.self) { try WorkerBackendChecks.validatePlanFiles(invalid) }
    }
}

// L07A: shared, on both hosts.
@Test func volumeMountDestinationReachesRequestedWorkloadRoot() {
    #expect(WorkerBackendChecks.volumeMountDestination(
        profile: .lean, destination: "/data") == "/data")
    #expect(WorkerBackendChecks.volumeMountDestination(
        profile: .full, destination: "/data") == "/host/data")
}

// L07A: shared, on both hosts.
@Test func secretEnvironmentReachesTheHelperEnvironmentNeverArgv() throws {
    let id = "22222222-2222-4222-8222-222222222222"
    let spec = WorkerExecutionSpec(argv: ["/bin/true"], environment: ["A": "plain"])
    for profile in [WorkerProfile.lean, .full] {
        let configuration = try WorkerBackendChecks.executionConfiguration(
            executionID: id, profile: profile, spec: spec,
            secretEnvironment: [("API_KEY", "value-in-memory"), ("TOKEN", "second")])
        #expect(!configuration.arguments.joined(separator: " ").contains("value-in-memory"))
        #expect(!configuration.arguments.joined(separator: " ").contains("second"))
        #expect(configuration.environmentVariables.contains("API_KEY=value-in-memory"))
        #expect(configuration.environmentVariables.contains("KOALA_SECRET_VARIABLES=API_KEY,TOKEN"))
    }
    let plain = try WorkerBackendChecks.executionConfiguration(
        executionID: id, profile: .lean, spec: spec)
    #expect(!plain.environmentVariables.contains { $0.hasPrefix("KOALA_SECRET_VARIABLES=") })
}

// W08C finding: replay protection had a lifetime cap of 4096 nonces, so a
// run that answered the manager's 500 ms status polls for about an hour
// refused every later request, including stop. Nonces now carry their issue
// time and are remembered only within the replay window.

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

@Test func replayProtectionLastsForTheLifeOfARun() throws {
    let clock = TestClock()
    let auth = try ReconnectAuthenticator(
        secret: Data(repeating: 7, count: 32), runID: "run-1", now: { clock.now })
    func request(_ nonce: String) -> WorkerControlRequest {
        WorkerControlRequest(operation: "status", runId: "run-1", nonce: nonce,
                             proof: auth.proof(operation: "status", nonce: nonce))
    }
    // 75 simulated minutes of two requests a second: over twice the old cap.
    for _ in 0..<9_000 {
        try auth.authenticate(request(ReconnectAuthenticator.makeNonce(at: clock.now)))
        clock.advance(0.5)
    }
    let stop = ReconnectAuthenticator.makeNonce(at: clock.now)
    try auth.authenticate(WorkerControlRequest(
        operation: "stop", runId: "run-1", nonce: stop, proof: auth.proof(operation: "stop", nonce: stop)))
    // A replay inside the window is refused.
    let fresh = request(ReconnectAuthenticator.makeNonce(at: clock.now))
    try auth.authenticate(fresh)
    clock.advance(60)
    #expect(throws: WorkerError.replayedNonce) { try auth.authenticate(fresh) }
    // Once the window has passed, the same request is refused for its age:
    // forgetting a nonce never makes it acceptable again.
    clock.advance(61)
    #expect(throws: WorkerError.authenticationFailed) { try auth.authenticate(fresh) }
    // Nonces from too far in the future, or without a time prefix, fail.
    let future = ReconnectAuthenticator.makeNonce(at: clock.now + 121)
    #expect(throws: WorkerError.authenticationFailed) { try auth.authenticate(request(future)) }
    #expect(throws: WorkerError.authenticationFailed) {
        try auth.authenticate(request(String(repeating: "z", count: 64)))
    }
    #expect(ReconnectAuthenticator.makeNonce() != ReconnectAuthenticator.makeNonce())
}

// MARK: C09F1: only an authenticated network-reattach may carry a descriptor

@Test func controlEndpointAcceptsADescriptorOnlyForAuthenticatedNetworkReattach() async throws {
    let secret = Data(repeating: 4, count: 32)
    let client = try ReconnectAuthenticator(secret: secret, runID: "run-1")
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("reattach.jsonl"),
        backend: FakeBackend())
    _ = try await worker.start()
    let endpoint = WorkerControlEndpoint(
        worker: worker, authenticator: try ReconnectAuthenticator(secret: secret, runID: "run-1"))
    func request(_ operation: String, proof: String? = nil) throws -> Data {
        let nonce = ReconnectAuthenticator.makeNonce()
        return try JSONEncoder().encode(WorkerControlRequest(
            operation: operation, runId: "run-1", nonce: nonce,
            proof: proof ?? client.proof(operation: operation, nonce: nonce)))
    }
    var datagram: [Int32] = [0, 0], stream: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, LibC.datagramSocket, 0, &datagram) == 0 && socketpair(AF_UNIX, LibC.streamSocket, 0, &stream) == 0)
    defer { (datagram + stream).forEach { close($0) } }
    // Any other operation with a descriptor is refused.
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.handle(try request("status"), descriptors: [datagram[0]])
    }
    // network-reattach needs exactly one datagram Unix socket.
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.handle(try request("network-reattach"), descriptors: [])
    }
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.handle(try request("network-reattach"), descriptors: [stream[0]])
    }
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.handle(try request("network-reattach"), descriptors: [datagram[0], datagram[1]])
    }
    // Without a valid proof nothing reaches the worker.
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.handle(
            try request("network-reattach", proof: String(repeating: "0", count: 64)), descriptors: [datagram[0]])
    }
    // Authenticated, but this VM has no network to rebuild: refused by the worker.
    await #expect(throws: WorkerError.self) {
        try await endpoint.handle(try request("network-reattach"), descriptors: [datagram[0]])
    }
    _ = await worker.stop(force: true)
}

// MARK: L01C1: the control socket's owner check, and Linux's missing backend

/// Only a peer with the expected UID is accepted (getpeereid on Darwin,
/// SO_PEERCRED on Linux).
@Test func controlSocketAcceptsOnlyTheOwnersUID() async throws {
    // A short directory: macOS's $TMPDIR is longer than a socket path
    // allows (104 bytes), as other socket tests here avoid (L01D).
    let directory = URL(fileURLWithPath: "/tmp/kwo-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("owner.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: path)
    defer { LibC.close(listener) }
    let owner = try WorkerControlServer.connect(to: path)
    let accepted = try await WorkerControlServer.acceptOwner(listener: listener, expectedUID: geteuid())
    LibC.close(accepted); LibC.close(owner)
    let stranger = try WorkerControlServer.connect(to: path)
    defer { LibC.close(stranger) }
    await #expect(throws: WorkerError.authenticationFailed) {
        _ = try await WorkerControlServer.acceptOwner(listener: listener, expectedUID: geteuid() &+ 1)
    }
}

#if !canImport(Virtualization)
/// On Linux there is no VM backend until L07: every operation refuses with
/// one line, and a worker built with the default backend cannot boot.
@Test func linuxDefaultBackendRefusesEveryOperation() async throws {
    let backend = defaultVirtualMachineBackend()
    #expect(backend is UnavailableVirtualMachineBackend)
    let refusal = WorkerError.backend("no virtual machine backend on this host yet")
    let null = FileHandle.nullDevice
    await #expect(throws: refusal) { try await backend.boot(plan: plan(), serialOutput: null, network: nil) }
    await #expect(throws: refusal) { try await backend.verifyReadiness(profile: .lean, timeoutSeconds: 1) }
    await #expect(throws: refusal) { try await backend.gracefulStop(profile: .lean, timeoutSeconds: 1) }
    await #expect(throws: refusal) { try await backend.forceStop() }
    await #expect(throws: refusal) { _ = try await backend.observedState() }
}
#endif

// W17B: the fake guest reports fixed figures; "no limit" (0) is left out.
extension FakeBackend: GuestStatisticsReporting {
    func guestStatistics() async -> GuestStatistics {
        .reported(memoryBytes: 1 << 20, memoryLimitBytes: 0, cpuMicroseconds: 5_000, processes: 2)
    }
}

@Test func controlEndpointAnswersStatisticsWithAProofOverTheFigures() async throws {
    let secret = Data(repeating: 4, count: 32)
    let client = try ReconnectAuthenticator(secret: secret, runID: "run-1")
    let worker = try ProductionVZWorker(
        bootstrap: bootstrap(), plan: plan(), journalURL: try temporary("statistics.jsonl"),
        backend: FakeBackend())
    let endpoint = WorkerControlEndpoint(
        worker: worker, authenticator: try ReconnectAuthenticator(secret: secret, runID: "run-1"))
    func ask() async throws -> (WorkerStatisticsResponse, String) {
        let nonce = ReconnectAuthenticator.makeNonce()
        let request = WorkerControlRequest(
            operation: "statistics", runId: "run-1", nonce: nonce,
            proof: client.proof(operation: "statistics", nonce: nonce))
        let data = try await endpoint.handle(try JSONEncoder().encode(request))
        return (try JSONDecoder().decode(WorkerStatisticsResponse.self, from: data), nonce)
    }
    // Before the VM runs, the answer is unavailable, not an error.
    let (early, _) = try await ask()
    #expect(early.guest == .unavailable("the VM is not running"))

    _ = try await worker.start()
    let (response, nonce) = try await ask()
    #expect(response.type == "statistics-response")
    #expect(response.guest.available && response.guest.memoryBytes == 1 << 20 && response.guest.processes == 2)
    #expect(response.guest.memoryLimitBytes == nil)
    #expect(client.verifyStatistics(response, nonce: nonce))
    // AC5: the proof covers the figures, the nonce and the worker instance.
    let forged = WorkerStatisticsResponse(
        runId: response.runId, workerInstanceId: response.workerInstanceId, nonce: nonce,
        guest: .reported(memoryBytes: 1, memoryLimitBytes: 0, cpuMicroseconds: 5_000, processes: 2),
        proof: response.proof)
    #expect(!client.verifyStatistics(forged, nonce: nonce))
    #expect(!client.verifyStatistics(response, nonce: ReconnectAuthenticator.makeNonce()))
    let moved = WorkerStatisticsResponse(
        runId: response.runId, workerInstanceId: "other", nonce: nonce, guest: response.guest, proof: response.proof)
    #expect(!client.verifyStatistics(moved, nonce: nonce))
    #expect(!(try ReconnectAuthenticator(secret: Data(repeating: 5, count: 32), runID: "run-1"))
        .verifyStatistics(response, nonce: nonce))

    // The worker keeps answering status after statistics.
    let statusNonce = ReconnectAuthenticator.makeNonce()
    let status = WorkerControlRequest(
        operation: "status", runId: "run-1", nonce: statusNonce,
        proof: client.proof(operation: "status", nonce: statusNonce))
    let answer = try JSONDecoder().decode(
        WorkerControlResponse.self, from: await endpoint.handle(try JSONEncoder().encode(status)))
    #expect(answer.phase == .ready && client.verifyResponse(answer, nonce: statusNonce))
    _ = await worker.stop(force: true)
}

/// C45 (#441): a worker socket queues many connects before it accepts any.
/// With a backlog of 4, macOS refused the fifth at once and Linux made it wait.
@Test func aWorkerSocketQueuesManyConnectsBeforeAnyAccept() throws {
    let root = URL(fileURLWithPath: "/tmp/kc45-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let socket = root.appendingPathComponent("execution.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
    defer { LibC.close(listener) }
    var clients: [Int32] = []
    defer { clients.forEach { LibC.close($0) } }
    for _ in 0..<16 {
        clients.append(try WorkerControlServer.connect(to: socket, receiveTimeoutSeconds: 1))
    }
    #expect(clients.count == 16)
}

/// C45 (#441): a connect the socket refuses sent nothing, so it is retried
/// until the socket listens, and gives up after about a second. C55 (#474):
/// the bounds don't depend on how fast a loaded host schedules the test.
@Test func aRefusedConnectIsRetriedThenGivesUp() throws {
    let root = URL(fileURLWithPath: "/tmp/kc45-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("late.sock").path
    // Bound but not yet listening: a connect is refused (ECONNREFUSED).
    let server = socket(AF_UNIX, LibC.streamSocket, 0)
    #expect(server >= 0)
    defer { LibC.close(server) }
    var address = try WorkerControlServer.unixAddress(path)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(bound == 0)
    let url = URL(fileURLWithPath: path)
    let started = Date()
    #expect(throws: WorkerError.self) { try WorkerControlServer.connect(to: url) }
    let gaveUp = Date().timeIntervalSince(started)
    // At least the window; the upper bound only rules out retrying forever.
    #expect(gaveUp >= 0.9 && gaveUp < 30, "retried for about a second (\(gaveUp) s)")
    // Listening later is accepted by the retry. The window here is long, so a
    // loaded host that runs the listen late still connects.
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) { _ = listen(server, 8) }
    let client = try WorkerControlServer.connect(to: url, retryMilliseconds: 60_000)
    LibC.close(client)
}
