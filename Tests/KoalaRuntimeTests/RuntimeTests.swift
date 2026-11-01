import KoalaSystem
import Foundation
import KoalaManager
import KoalaRuntime
import KoalaWorker
import Testing
@_spi(Testing) import KoalaCore

private struct TestPlanResolver: WorkerLaunchPlanResolving {
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        throw RuntimeProcessError.invalidConfiguration("test resolver not called")
    }
}

private struct TestVerifier: WorkerExecutableVerifying {
    let failure: RuntimeProcessError?
    func verify(executable: URL, identifier: String) throws {
        if let failure { throw failure }
    }
}

private struct TestIdentityReader: WorkerProcessIdentityReading {
    let value: String?
    func identity(pid: Int32) throws -> String? { value }
}

private func privateDirectory(_ label: String) throws -> URL {
    let value = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c09c-\(label)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(
        at: value, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    return value
}

private func privateFile(_ url: URL, data: Data = Data()) throws {
    FileManager.default.createFile(
        atPath: url.path, contents: data,
        attributes: [.posixPermissions: 0o600])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

private func recoveryFixture(
    root: URL, runID: String, pid: Int32?, start: String?
) async throws -> (StateStore, RecoveryRunSnapshot, VMSnapshot, RunSnapshot, VMCurrentSpecSnapshot) {
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let created = "2026-10-03T04:00:00Z"
    _ = try await store.createVM(VMCreation(
        id: "vm-1", name: "vm-1", mode: .service, cleanupPolicy: .retain,
        normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
        imageDigest: "sha256:image",
        runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        profileID: "lean-v1", operationID: "create-1", createdAt: created))
    _ = try await store.completeCreation(
        vmID: "vm-1", operationID: "create-1", completedAt: created)
    _ = try await store.beginRun(RunCreation(
        id: runID, vmID: "vm-1", operationID: "start-1",
        ownerInstanceID: "worker-1", ownerPID: pid,
        ownerStartIdentity: start, createdAt: created,
        leases: [], reservations: []))
    let recovery = try #require(try await store.recoveryInventory().first)
    return (
        store, recovery, try await store.vm(id: "vm-1"),
        try await store.run(id: runID), try await store.currentSpec(vmID: "vm-1"))
}

@Test func runtimeLayoutRejectsTraversalAndDerivesFixedNames() throws {
    let root = URL(fileURLWithPath: "/tmp/koala-runtime-test")
    #expect(throws: RuntimeProcessError.self) {
        try RuntimeLayout(root: root, runID: "../escape")
    }
    let layout = try RuntimeLayout(root: root, runID: "run-01")
    #expect(layout.directory.path == "/tmp/koala-runtime-test/run-01")
    #expect(layout.secret.lastPathComponent == "reconnect.secret")
    #expect(layout.socket.lastPathComponent == "control.sock")
    #expect(layout.executionSocket.lastPathComponent == "execution.sock")
    #expect(layout.streamSocket.lastPathComponent == "stream.sock")
}

@Test func inheritedJournalRecoversContiguousPrefix() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c09c-journal-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("events.jsonl")
    var first: WorkerJournal? = try WorkerJournal(
        url: url, runID: "run-1", workerID: "worker-1")
    _ = try first?.append(kind: "starting", durable: true)
    first = nil
    let descriptor = open(url.path, O_RDWR | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
    defer { close(descriptor) }
    let inherited = try WorkerJournal(
        inheritedDescriptor: descriptor, runID: "run-1", workerID: "worker-1")
    #expect(inherited.highWater == 1)
    _ = try inherited.append(kind: "ready", durable: true)
    #expect(inherited.highWater == 2)
}

// S04A1: a run whose identity was never bound is named by its spawn record,
// for this run and worker instance only, and only while that process lives.
@Test func runtimeLookupNamesAnUnboundRunFromItsSpawnRecord() async throws {
    let root = try privateDirectory("unbound")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(root: root, runID: "run-unbound", pid: nil, start: nil)
    #expect(values.1.run.ownerPID == nil && values.1.run.ownerStartIdentity == nil)
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let layout = try RuntimeLayout(root: runtimeRoot, runID: "run-unbound")
    try FileManager.default.createDirectory(
        at: layout.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try privateFile(layout.secret, data: Data(repeating: 7, count: 32))
    try privateFile(layout.journal)
    try privateFile(layout.lease)
    let lease = open(layout.lease.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    defer { if lease >= 0 { _ = flock(lease, LOCK_UN); close(lease) } }
    #expect(flock(lease, LOCK_EX | LOCK_NB) == 0)
    func runtime(_ identity: String) throws -> ProductionWorkerRuntime {
        try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"), codeIdentifier: "test"),
            resolver: TestPlanResolver(), verifier: TestVerifier(failure: nil),
            identityReader: TestIdentityReader(value: identity))
    }
    try privateFile(layout.process, data: try JSONEncoder().encode(RuntimeProcessRecord(
        runID: "run-unbound", workerInstanceID: "worker-1", pid: 4242, processStartIdentity: "10:20")))
    guard case .found(let handle) = await try runtime("10:20").locate(values.1) else {
        Issue.record("the spawn record did not name the unbound run's live worker"); return
    }
    #expect(handle.pid == 4242 && handle.processStartIdentity == "10:20")
    // A reused PID (another start identity) while the lease is held stays uncertain.
    guard case .uncertain = await try runtime("99:99").locate(values.1) else {
        Issue.record("a reused PID was trusted"); return
    }
    // A record for another worker instance is never trusted.
    try FileManager.default.removeItem(at: layout.process)
    try privateFile(layout.process, data: try JSONEncoder().encode(RuntimeProcessRecord(
        runID: "run-unbound", workerInstanceID: "worker-2", pid: 4242, processStartIdentity: "10:20")))
    guard case .uncertain = await try runtime("10:20").locate(values.1) else {
        Issue.record("another worker instance's record was trusted"); return
    }
}

// S04A1: launch makes the run's directory before it spawns anything, so an
// unbound run without one was never launched. A bound run without its
// directory stays uncertain while its worker lives (L17).
@Test func anUnboundRunWithoutItsDirectoryWasNeverLaunched() async throws {
    let root = try privateDirectory("never")
    defer { try? FileManager.default.removeItem(at: root) }
    let unbound = try await recoveryFixture(root: root, runID: "run-never", pid: nil, start: nil)
    let runtimeRoot = root.appendingPathComponent("runtime")
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"), codeIdentifier: "test"),
        resolver: TestPlanResolver(), verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: "10:20"))
    guard case .confirmedAbsent(let evidence) = await runtime.locate(unbound.1) else {
        Issue.record("an unbound run with no directory was not confirmed absent"); return
    }
    #expect(String(decoding: evidence, as: UTF8.self).contains("run-directory-absent"))

    let other = try privateDirectory("bound")
    defer { try? FileManager.default.removeItem(at: other) }
    let bound = try await recoveryFixture(root: other, runID: "run-bound", pid: 4242, start: "10:20")
    guard case .uncertain = await runtime.locate(bound.1) else {
        Issue.record("a bound run without its directory was taken as absent"); return
    }
}

private struct FailingIdentityReader: WorkerProcessIdentityReading {
    func identity(pid: Int32) throws -> String? { throw RuntimeProcessError.process("identity unreadable") }
}

// L17: a bound run whose directory is gone (Linux: a logout without linger
// removed `/run/user/UID`) is absent once no process has its worker's start
// identity. A live worker, or an identity that cannot be read, stays
// uncertain; macOS keeps S04A1's rule.
@Test func aBoundRunWithoutItsDirectoryIsAbsentOnlyOnceItsWorkerIsGone() async throws {
    let root = try privateDirectory("logout")
    defer { try? FileManager.default.removeItem(at: root) }
    let bound = try await recoveryFixture(root: root, runID: "run-logout", pid: 4242, start: "10:20")
    let runtimeRoot = root.appendingPathComponent("runtime")
    func runtime(_ reader: any WorkerProcessIdentityReading) throws -> ProductionWorkerRuntime {
        try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"), codeIdentifier: "test"),
            resolver: TestPlanResolver(), verifier: TestVerifier(failure: nil),
            identityReader: reader)
    }
    guard case .uncertain = await try runtime(TestIdentityReader(value: "10:20")).locate(bound.1) else {
        Issue.record("a bound run whose worker lives was taken as absent"); return
    }
    guard case .uncertain = await try runtime(FailingIdentityReader()).locate(bound.1) else {
        Issue.record("an unreadable identity was taken as absent"); return
    }
    for reader in [TestIdentityReader(value: nil), TestIdentityReader(value: "99:99")] {
        let result = await try runtime(reader).locate(bound.1)
        #if os(Linux)
        guard case .confirmedAbsent(let evidence) = result else {
            Issue.record("a bound run with no directory and no worker stayed \(result)"); return
        }
        #expect(String(decoding: evidence, as: UTF8.self).contains("run-directory-and-worker-absent"))
        #else
        guard case .uncertain = result else {
            Issue.record("macOS confirmed a bound run without its directory"); return
        }
        #endif
    }
    // With the directory present the rule does not apply: the spawn record decides.
    let layout = try RuntimeLayout(root: runtimeRoot, runID: "run-logout")
    try FileManager.default.createDirectory(
        at: layout.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try privateFile(layout.lease)
    let lease = open(layout.lease.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    defer { if lease >= 0 { _ = flock(lease, LOCK_UN); close(lease) } }
    #expect(flock(lease, LOCK_EX | LOCK_NB) == 0)
    guard case .uncertain = await try runtime(TestIdentityReader(value: nil)).locate(bound.1) else {
        Issue.record("a held lease without a spawn record was taken as absent"); return
    }
}

@Test func runtimeLookupRequiresLeaseAndExactProcessIdentity() async throws {
    let root = try privateDirectory("lookup")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(
        root: root, runID: "run-lookup", pid: 4242, start: "10:20")
    _ = values.0
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let layout = try RuntimeLayout(root: runtimeRoot, runID: "run-lookup")
    try FileManager.default.createDirectory(
        at: layout.directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try privateFile(layout.secret, data: Data(repeating: 7, count: 32))
    try privateFile(layout.journal)
    try privateFile(layout.lease)
    let record = RuntimeProcessRecord(
        runID: "run-lookup", workerInstanceID: "worker-1",
        pid: 4242, processStartIdentity: "10:20")
    try privateFile(layout.process, data: try JSONEncoder().encode(record))
    let lease = open(layout.lease.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    #expect(lease >= 0)
    defer { if lease >= 0 { _ = flock(lease, LOCK_UN); close(lease) } }
    #expect(flock(lease, LOCK_EX | LOCK_NB) == 0)
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: "10:20"))
    let result = await runtime.locate(values.1)
    guard case .found(let handle) = result else {
        Issue.record("matching process and held lease were not found")
        return
    }
    #expect(handle.pid == 4242)
    #expect(handle.reconnectSecret == Data(repeating: 7, count: 32))

    let mismatched = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: "99:99"))
    guard case .uncertain = await mismatched.locate(values.1) else {
        Issue.record("reused process identity did not remain uncertain while lease was held")
        return
    }
}

@Test func releasedLeaseConfirmsAbsenceWithoutCredential() async throws {
    let root = try privateDirectory("absent")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(
        root: root, runID: "run-absent", pid: 5252, start: "30:40")
    _ = values.0
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let layout = try RuntimeLayout(root: runtimeRoot, runID: "run-absent")
    try FileManager.default.createDirectory(
        at: layout.directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try privateFile(layout.lease)
    try privateFile(layout.process, data: try JSONEncoder().encode(RuntimeProcessRecord(
        runID: "run-absent", workerInstanceID: "worker-1",
        pid: 5252, processStartIdentity: "30:40")))
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: nil))
    guard case .confirmedAbsent(let evidence) = await runtime.locate(values.1) else {
        Issue.record("absent process with released lease was not confirmed")
        return
    }
    #expect(String(decoding: evidence, as: UTF8.self).contains("process-and-lease-absent"))
}

@Test func runtimeLookupRejectsNonCanonicalCredentialLength() async throws {
    let root = try privateDirectory("credential-length")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(
        root: root, runID: "run-credential", pid: 4343, start: "11:21")
    _ = values.0
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let layout = try RuntimeLayout(root: runtimeRoot, runID: "run-credential")
    try FileManager.default.createDirectory(
        at: layout.directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try privateFile(layout.secret, data: Data(repeating: 7, count: 33))
    try privateFile(layout.journal)
    try privateFile(layout.lease)
    try privateFile(layout.process, data: try JSONEncoder().encode(RuntimeProcessRecord(
        runID: "run-credential", workerInstanceID: "worker-1",
        pid: 4343, processStartIdentity: "11:21")))
    let lease = open(layout.lease.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    #expect(lease >= 0)
    defer { if lease >= 0 { _ = flock(lease, LOCK_UN); close(lease) } }
    #expect(flock(lease, LOCK_EX | LOCK_NB) == 0)
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: "11:21"))
    guard case .uncertain(let reason) = await runtime.locate(values.1) else {
        Issue.record("non-canonical credential length did not fail closed")
        return
    }
    #expect(reason == "runtime credential length")
}

@Test func missingPostSpawnRecordConvergesAfterLeaseRelease() async throws {
    let root = try privateDirectory("missing-record")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(
        root: root, runID: "run-missing", pid: 6262, start: "50:60")
    _ = values.0
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let layout = try RuntimeLayout(root: runtimeRoot, runID: "run-missing")
    try FileManager.default.createDirectory(
        at: layout.directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try privateFile(layout.lease)
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: nil))
    guard case .confirmedAbsent = await runtime.locate(values.1) else {
        Issue.record("missing post-spawn record did not converge after lease release")
        return
    }
}

@Test func verifierFailureIsDefinitelyNotStarted() async throws {
    let root = try privateDirectory("verifier")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(
        root: root, runID: "run-verifier", pid: 7272, start: "70:80")
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: .codeIdentity("rejected")),
        identityReader: TestIdentityReader(value: nil))
    do {
        _ = try await runtime.launch(WorkerLaunchRequest(
            vm: values.2, run: values.3, spec: values.4))
        Issue.record("code identity failure unexpectedly launched")
    } catch WorkerLaunchFailure.definitelyNotStarted {
        #expect(!FileManager.default.fileExists(
            atPath: runtimeRoot.appendingPathComponent("run-verifier").path))
    } catch {
        Issue.record("code identity failure had wrong classification: \(error)")
    }
}

@Test func resolverFailureIsDefinitelyNotStartedWithoutRunArtifacts() async throws {
    let root = try privateDirectory("resolver")
    defer { try? FileManager.default.removeItem(at: root) }
    let values = try await recoveryFixture(
        root: root, runID: "run-resolver", pid: 7373, start: "71:81")
    let runtimeRoot = root.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(
        at: runtimeRoot, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: "/bin/echo"),
            codeIdentifier: "test"), resolver: TestPlanResolver(),
        verifier: TestVerifier(failure: nil),
        identityReader: TestIdentityReader(value: nil))
    do {
        _ = try await runtime.launch(WorkerLaunchRequest(
            vm: values.2, run: values.3, spec: values.4))
        Issue.record("resolver failure unexpectedly launched")
    } catch WorkerLaunchFailure.definitelyNotStarted {
        #expect(!FileManager.default.fileExists(
            atPath: runtimeRoot.appendingPathComponent("run-resolver").path))
    } catch {
        Issue.record("resolver failure had wrong classification: \(error)")
    }
}
