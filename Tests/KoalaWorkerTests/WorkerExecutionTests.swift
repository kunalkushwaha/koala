import KoalaSystem
import Foundation
import Testing
@testable import KoalaWorker

private actor ExecutionBackendProbe: GuestExecutionBackend {
    var starts = 0
    var queries = 0
    var cancellations = 0
    var startObservation: GuestExecutionObservation
    var queryObservation: GuestExecutionObservation
    let startDelayNanoseconds: UInt64
    let queryDelayNanoseconds: UInt64
    let cancellation: GuestExecutionCancellationResult
    let cancellationDelayNanoseconds: UInt64

    init(
        start: GuestExecutionObservation = .running(
            observedAt: "2027-01-01T00:00:01.000Z"),
        query: GuestExecutionObservation = .unknown,
        startDelayNanoseconds: UInt64 = 0,
        queryDelayNanoseconds: UInt64 = 0,
        cancellation: GuestExecutionCancellationResult = .init(
            observation: .signaled(
                signal: 15, observedAt: "2027-01-01T00:00:03.000Z"),
            killSent: false),
        cancellationDelayNanoseconds: UInt64 = 0
    ) {
        startObservation = start; queryObservation = query
        self.startDelayNanoseconds = startDelayNanoseconds
        self.queryDelayNanoseconds = queryDelayNanoseconds
        self.cancellation = cancellation
        self.cancellationDelayNanoseconds = cancellationDelayNanoseconds
    }

    func start(
        executionID: String, kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> GuestExecutionObservation {
        starts += 1
        if startDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: startDelayNanoseconds)
        }
        return startObservation
    }

    func query(executionID: String) async throws -> GuestExecutionObservation {
        if queryDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: queryDelayNanoseconds)
        }
        queries += 1; return queryObservation
    }

    func cancel(
        executionID: String, graceNanoseconds: UInt64
    ) async throws -> GuestExecutionCancellationResult {
        cancellations += 1
        if cancellationDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: cancellationDelayNanoseconds)
        }
        return cancellation
    }

    func counts() -> (Int, Int) { (starts, queries) }
    func cancellationCount() -> Int { cancellations }
}

private actor ImmediateStreamingBackend: GuestExecutionBackend {
    let hub: ExecutionStreamHub
    private(set) var registeredBeforeDispatch = false

    init(hub: ExecutionStreamHub) { self.hub = hub }

    func start(
        executionID: String, kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> GuestExecutionObservation {
        registeredBeforeDispatch = (try? await hub.snapshot(executionID: executionID)) != nil
        _ = try await hub.append(
            executionID: executionID, channel: spec.terminal ? .pty : .stdout,
            bytes: Data("before-result".utf8))
        return .exited(code: 7, observedAt: "2027-01-01T00:00:03.000Z")
    }

    func query(executionID: String) async throws -> GuestExecutionObservation { .unknown }
}

@Test func executionEngineRegistersStreamAndPublishesResultAfterDurableRecord() async throws {
    let (root, journal) = try executionJournal("stream-order")
    defer { try? FileManager.default.removeItem(at: root) }
    let hub = try ExecutionStreamHub(runID: "run-execution")
    let backend = ImmediateStreamingBackend(hub: hub)
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend, streamHub: hub)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/echo", "stream"])
    let result = try await engine.start(
        executionID: id, kind: .exec, requestDigest: spec.digest(), spec: spec)
    #expect(await backend.registeredBeforeDispatch)
    #expect(result.state == .completed && result.exitCode == 7)
    let attachment = try await hub.attach(
        executionID: id, expectedRunID: "run-execution",
        afterSequence: nil, wantsWrite: false)
    let events = try await hub.pull(subscriberID: attachment.subscriberID)
    #expect(events == [
        .output(.init(sequence: 1, channel: .stdout, bytes: Data("before-result".utf8))),
        .result(result),
    ])
    #expect(journal.records.last?.kind == "execution-result")
    let repeated = try await engine.query(executionID: id, requestDigest: spec.digest())
    #expect(repeated == result)
}

@Test func executionEngineObservesTerminalResultWithoutAPIQuery() async throws {
    let (root, journal) = try executionJournal("stream-observer")
    defer { try? FileManager.default.removeItem(at: root) }
    let hub = try ExecutionStreamHub(runID: "run-execution")
    let backend = ExecutionBackendProbe(query: .exited(
        code: 19, observedAt: "2027-01-01T00:00:04.000Z"))
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend, streamHub: hub)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/true"])
    let started = try await engine.start(
        executionID: id, kind: .exec, requestDigest: spec.digest(), spec: spec)
    #expect(started.state == .running)
    let attachment = try await hub.attach(
        executionID: id, expectedRunID: "run-execution",
        afterSequence: nil, wantsWrite: false)
    var terminal: WorkerExecutionStatus?
    for _ in 0..<100 {
        let events = try await hub.pull(subscriberID: attachment.subscriberID)
        if case .result(let result) = events.last { terminal = result; break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(terminal?.state == .completed)
    #expect(terminal?.exitCode == 19)
    #expect(journal.records.last?.kind == "execution-result")
    #expect(await backend.counts().1 >= 1)
}

@Test func executionEngineJournalsOneResultAcrossObserverAndConcurrentQueries() async throws {
    let (root, journal) = try executionJournal("stream-observer-race")
    defer { try? FileManager.default.removeItem(at: root) }
    let hub = try ExecutionStreamHub(runID: "run-execution")
    let backend = ExecutionBackendProbe(
        query: .exited(code: 0, observedAt: "2027-01-01T00:00:05.000Z"),
        queryDelayNanoseconds: 10_000_000)
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend, streamHub: hub)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/true"])
    let digest = try spec.digest()
    _ = try await engine.start(
        executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    try await withThrowingTaskGroup(of: WorkerExecutionStatus.self) { group in
        for _ in 0..<16 {
            group.addTask {
                try await engine.query(executionID: id, requestDigest: digest)
            }
        }
        for try await result in group {
            #expect([.running, .completed].contains(result.state))
        }
    }
    for _ in 0..<100 {
        if journal.records.filter({ $0.kind == "execution-result" }).count == 1 { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(journal.records.filter { $0.kind == "execution-result" }.count == 1)
}

@Test func concurrentExecutionRetriesDispatchAtMostOnce() async throws {
    let (root, journal) = try executionJournal("concurrent-dedup")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe(startDelayNanoseconds: 30_000_000)
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/echo", "concurrent"])
    let digest = try spec.digest()
    try await withThrowingTaskGroup(of: WorkerExecutionStatus.self) { group in
        for _ in 0..<16 {
            group.addTask {
                try await engine.start(
                    executionID: id, kind: .exec,
                    requestDigest: digest, spec: spec)
            }
        }
        var count = 0
        for try await status in group {
            #expect([.pending, .running].contains(status.state))
            count += 1
        }
        #expect(count == 16)
    }
    #expect(await backend.counts().0 == 1)
    let recoveredJournal = try WorkerJournal(
        url: root.appendingPathComponent("events.jsonl"),
        runID: "run-execution", workerID: "worker-execution")
    let recoveredBackend = ExecutionBackendProbe(query: .exited(
        code: 0, observedAt: "2027-01-01T00:00:02.000Z"))
    let recovered = try WorkerExecutionEngine(
        journal: recoveredJournal, backend: recoveredBackend)
    #expect(try await recovered.query(
        executionID: id, requestDigest: digest).state == .completed)
    #expect(await recoveredBackend.counts() == (0, 1))
}

@Test func concurrentCancellationIssuesOneTermKillSequenceAndOneResult() async throws {
    let (root, journal) = try executionJournal("cancel-dedup")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe(
        cancellation: .init(
            observation: .signaled(
                signal: 9, observedAt: "2027-01-01T00:00:05.000Z"),
            killSent: true),
        cancellationDelayNanoseconds: 30_000_000)
    let engine = try WorkerExecutionEngine(
        journal: journal, backend: backend,
        cancellationGraceNanoseconds: 1)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/sleep", "100"])
    let digest = try spec.digest()
    _ = try await engine.start(
        executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    try await withThrowingTaskGroup(of: WorkerExecutionStatus.self) { group in
        for _ in 0..<16 {
            group.addTask {
                try await engine.cancel(executionID: id, kind: .exec, requestDigest: digest)
            }
        }
        for try await result in group {
            #expect(result.state == .completed)
            #expect(result.reason == .signaled && result.signal == 9)
        }
    }
    #expect(await backend.cancellationCount() == 1)
    #expect(journal.records.filter { $0.kind == "execution-cancel-term" }.count == 1)
    #expect(journal.records.filter { $0.kind == "execution-cancel-kill" }.count == 1)
    #expect(journal.records.filter { $0.kind == "execution-result" }.count == 1)
}

private func executionJournal(_ name: String) throws -> (URL, WorkerJournal) {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(
        "kw1-\(name)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    return (root, try WorkerJournal(
        url: root.appendingPathComponent("events.jsonl"),
        runID: "run-execution", workerID: "worker-execution"))
}

@Test func executionEngineStartsOnceAndRejectsChangedDigest() async throws {
    let (root, journal) = try executionJournal("dedup")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe()
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/echo", "hello"])
    let digest = try spec.digest()
    let first = try await engine.start(
        executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(first.state == .running && first.lastJournalSequence == 2)
    let duplicate = try await engine.start(
        executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(duplicate.state == .running)
    #expect(await backend.counts().0 == 1)
    let changed = WorkerExecutionSpec(argv: ["/bin/echo", "changed"])
    await #expect(throws: WorkerError.self) {
        try await engine.start(
            executionID: id, kind: .exec,
            requestDigest: try changed.digest(), spec: changed)
    }
}

@Test func executionEnginePersistsAsynchronousGuestStartFailure() async throws {
    let observed = "2027-01-01T00:00:01.000Z"
    let (root, journal) = try executionJournal("async-start-failed")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe(start: .startFailed(observedAt: observed))
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/missing"])
    let result = try await engine.start(
        executionID: id, kind: .exec,
        requestDigest: try spec.digest(), spec: spec)
    #expect(result.state == .failed)
    #expect(result.reason == .startFailed)
    #expect(result.exitCode == nil && result.signal == nil)
}

@Test func executionEngineRecoversIntentAndQueriesWithoutReplay() async throws {
    let (root, journal) = try executionJournal("recover")
    defer { try? FileManager.default.removeItem(at: root) }
    let firstBackend = ExecutionBackendProbe(start: .unknown)
    let first = try WorkerExecutionEngine(journal: journal, backend: firstBackend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/false"])
    let digest = try spec.digest()
    #expect(try await first.start(
        executionID: id, kind: .primary,
        requestDigest: digest, spec: spec).state == .pending)

    let recoveredJournal = try WorkerJournal(
        url: root.appendingPathComponent("events.jsonl"),
        runID: "run-execution", workerID: "worker-execution")
    let recoveredBackend = ExecutionBackendProbe(query: .exited(
        code: 23, observedAt: "2027-01-01T00:00:02.000Z"))
    let recovered = try WorkerExecutionEngine(
        journal: recoveredJournal, backend: recoveredBackend)
    let result = try await recovered.query(executionID: id, requestDigest: digest)
    #expect(result.state == .completed && result.reason == .exited)
    #expect(result.exitCode == 23 && result.lastJournalSequence == 2)
    #expect(await firstBackend.counts().0 == 1)
    #expect(await recoveredBackend.counts() == (0, 1))
    let terminalJournal = try WorkerJournal(
        url: root.appendingPathComponent("events.jsonl"),
        runID: "run-execution", workerID: "worker-execution")
    let terminalBackend = ExecutionBackendProbe()
    let terminal = try WorkerExecutionEngine(
        journal: terminalJournal, backend: terminalBackend)
    let replay = try await terminal.query(executionID: id, requestDigest: digest)
    #expect(replay.state == .completed && replay.exitCode == 23)
    #expect(await terminalBackend.counts() == (0, 0))
    #expect(!String(decoding: try Data(
        contentsOf: root.appendingPathComponent("events.jsonl")), as: UTF8.self)
        .contains("/bin/false"))
}

@Test func executionEndpointAuthenticatesBindsResponseAndRejectsReplay() async throws {
    let (root, journal) = try executionJournal("endpoint")
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try WorkerExecutionEngine(
        journal: journal, backend: ExecutionBackendProbe())
    let secret = Data(repeating: 0x4a, count: 32)
    let authenticator = try ReconnectAuthenticator(
        secret: secret, runID: "run-execution")
    let endpoint = WorkerExecutionEndpoint(
        runID: "run-execution", workerInstanceID: "worker-execution",
        engine: engine, authenticator: authenticator)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(
        argv: ["/usr/bin/id"], environment: ["LANG": "C"], cwd: "/tmp",
        user: "1000:1000")
    let digest = try spec.digest()
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerExecutionRequest(
        operation: "execution-start", runId: "run-execution", executionId: id,
        kind: .exec, requestDigest: digest, nonce: nonce,
        proof: authenticator.executionProof(
            operation: "execution-start", executionID: id,
            kind: .exec, requestDigest: digest, nonce: nonce), spec: spec)
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let responseData = try await endpoint.handle(encoder.encode(request))
    let response = try JSONDecoder().decode(WorkerExecutionResponse.self, from: responseData)
    #expect(authenticator.verifyExecutionResponse(response, nonce: nonce))
    #expect(response.status.state == .running && response.status.executionId == id)
    let responseObject = try #require(
        JSONSerialization.jsonObject(with: responseData) as? [String: Any])
    let statusObject = try #require(responseObject["status"] as? [String: Any])
    #expect(statusObject["reason"] is NSNull && statusObject["exitCode"] is NSNull)
    let queryNonce = ReconnectAuthenticator.makeNonce()
    let query = WorkerExecutionRequest(
        operation: "execution-query", runId: "run-execution", executionId: id,
        kind: .exec, requestDigest: digest, nonce: queryNonce,
        proof: authenticator.executionProof(
            operation: "execution-query", executionID: id,
            kind: .exec, requestDigest: digest, nonce: queryNonce), spec: nil)
    let queryData = try encoder.encode(query)
    let queryObject = try #require(
        JSONSerialization.jsonObject(with: queryData) as? [String: Any])
    #expect(queryObject["spec"] is NSNull)
    let queryResponseData = try await endpoint.handle(queryData)
    let queryResponse = try JSONDecoder().decode(
        WorkerExecutionResponse.self, from: queryResponseData)
    #expect(authenticator.verifyExecutionResponse(queryResponse, nonce: queryNonce))
    #expect(queryResponse.status.state == .running)
    let cancelNonce = ReconnectAuthenticator.makeNonce()
    let cancel = WorkerExecutionRequest(
        operation: "execution-cancel", runId: "run-execution", executionId: id,
        kind: .exec, requestDigest: digest, nonce: cancelNonce,
        proof: authenticator.executionProof(
            operation: "execution-cancel", executionID: id,
            kind: .exec, requestDigest: digest, nonce: cancelNonce), spec: nil)
    let cancelResponseData = try await endpoint.handle(encoder.encode(cancel))
    let cancelResponse = try JSONDecoder().decode(
        WorkerExecutionResponse.self, from: cancelResponseData)
    #expect(authenticator.verifyExecutionResponse(cancelResponse, nonce: cancelNonce))
    #expect(cancelResponse.status.reason == .signaled)
    let tamperedNonce = ReconnectAuthenticator.makeNonce()
    let tamperedKind = WorkerExecutionRequest(
        operation: "execution-query", runId: "run-execution", executionId: id,
        kind: .primary, requestDigest: digest, nonce: tamperedNonce,
        proof: authenticator.executionProof(
            operation: "execution-query", executionID: id,
            kind: .exec, requestDigest: digest, nonce: tamperedNonce), spec: nil)
    await #expect(throws: WorkerError.self) {
        try await endpoint.handle(encoder.encode(tamperedKind))
    }
    await #expect(throws: WorkerError.self) {
        try await endpoint.handle(encoder.encode(request))
    }
}

@Test func executionEndpointRejectsUnknownNestedAuthorityAndOversizedInput() async throws {
    let (root, journal) = try executionJournal("host-authority")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe()
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let secret = Data(repeating: 0x5b, count: 32)
    let authenticator = try ReconnectAuthenticator(
        secret: secret, runID: "run-execution")
    let endpoint = WorkerExecutionEndpoint(
        runID: "run-execution", workerInstanceID: "worker-execution",
        engine: engine, authenticator: authenticator)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/true"])
    let digest = try spec.digest()
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerExecutionRequest(
        operation: "execution-start", runId: "run-execution", executionId: id,
        kind: .exec, requestDigest: digest, nonce: nonce,
        proof: authenticator.executionProof(
            operation: "execution-start", executionID: id,
            kind: .exec, requestDigest: digest, nonce: nonce), spec: spec)
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var object = try #require(
        JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
    var specObject = try #require(object["spec"] as? [String: Any])
    specObject["hostPath"] = "/Users/example/.ssh"
    object["spec"] = specObject
    await #expect(throws: WorkerError.self) {
        try await endpoint.handle(JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys]))
    }
    let oversized = WorkerExecutionSpec(argv: [String(repeating: "x", count: 4097)])
    await #expect(throws: WorkerError.self) {
        try await engine.start(
            executionID: UUID().uuidString.lowercased(), kind: .exec,
            requestDigest: try oversized.digest(), spec: oversized)
    }
    #expect(await backend.counts().0 == 0)
}

@Test func executionServerUsesSeparateOwnerOnlyFramedSocket() async throws {
    let (root, journal) = try executionJournal("socket")
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try WorkerExecutionEngine(
        journal: journal, backend: ExecutionBackendProbe())
    let secret = Data(repeating: 0x6c, count: 32)
    let authenticator = try ReconnectAuthenticator(
        secret: secret, runID: "run-execution")
    let endpoint = WorkerExecutionEndpoint(
        runID: "run-execution", workerInstanceID: "worker-execution",
        engine: engine, authenticator: authenticator)
    let socket = root.appendingPathComponent("execution.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
    defer { close(listener) }
    let server = try WorkerExecutionServer(
        inheritedListener: listener, endpoint: endpoint)
    let serve = Task { try await server.serveOne() }
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/true"])
    let digest = try spec.digest()
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerExecutionRequest(
        operation: "execution-start", runId: "run-execution", executionId: id,
        kind: .exec, requestDigest: digest, nonce: nonce,
        proof: authenticator.executionProof(
            operation: "execution-start", executionID: id,
            kind: .exec, requestDigest: digest, nonce: nonce), spec: spec)
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let descriptor = try WorkerControlServer.connect(to: socket)
    defer { close(descriptor) }
    let data = try WorkerControlServer.exchange(encoder.encode(request), on: descriptor)
    try await serve.value
    let response = try JSONDecoder().decode(WorkerExecutionResponse.self, from: data)
    #expect(authenticator.verifyExecutionResponse(response, nonce: nonce))
    let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

// MARK: W10B: the guest's start errno

@Test func startErrnoIsReportedAuthenticatedAndNotJournaled() async throws {
    let observed = "2027-01-01T00:00:01.000Z"
    let (root, journal) = try executionJournal("start-errno")
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try WorkerExecutionEngine(
        journal: journal, backend: ExecutionBackendProbe(start: .startFailed(observedAt: observed, errno: 2)))
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/missing"])
    let result = try await engine.start(executionID: id, kind: .exec, requestDigest: try spec.digest(), spec: spec)
    #expect(result.state == .failed && result.reason == .startFailed && result.startErrno == 2)

    // The response MAC covers the errno: changing it fails verification.
    let authenticator = try ReconnectAuthenticator(secret: Data(repeating: 0x4b, count: 32), runID: "run-errno")
    let nonce = ReconnectAuthenticator.makeNonce()
    let proof = authenticator.executionResponseProof(nonce: nonce, workerInstanceID: "w", status: result)
    #expect(authenticator.verifyExecutionResponse(
        WorkerExecutionResponse(runId: "run-errno", workerInstanceId: "w", nonce: nonce, proof: proof, status: result),
        nonce: nonce))
    let tampered = WorkerExecutionStatus(
        executionId: result.executionId, requestDigest: result.requestDigest, kind: result.kind,
        state: result.state, reason: result.reason, exitCode: nil, signal: nil,
        observedAt: result.observedAt, lastJournalSequence: result.lastJournalSequence, startErrno: 13)
    #expect(!authenticator.verifyExecutionResponse(
        WorkerExecutionResponse(runId: "run-errno", workerInstanceId: "w", nonce: nonce, proof: proof, status: tampered),
        nonce: nonce))

    // Absent from the encoding when nil, so other responses are unchanged.
    let plain = WorkerExecutionStatus(
        executionId: id, requestDigest: result.requestDigest, kind: .exec, state: .running,
        reason: nil, exitCode: nil, signal: nil, observedAt: observed, lastJournalSequence: 1)
    #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("startErrno"))
    #expect(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("\"startErrno\":2"))

    // The journal is unchanged: a recovered engine keeps the result, without the errno.
    let recovered = try WorkerExecutionEngine(journal: journal, backend: ExecutionBackendProbe())
    let replay = try await recovered.start(executionID: id, kind: .exec, requestDigest: try spec.digest(), spec: spec)
    #expect(replay.state == .failed && replay.reason == .startFailed && replay.startErrno == nil)
}

// MARK: C14: an execution the worker never received

private func reopened(_ root: URL) throws -> WorkerJournal {
    try WorkerJournal(
        url: root.appendingPathComponent("events.jsonl"),
        runID: "run-execution", workerID: "worker-execution")
}

@Test func abandonFencesAnExecutionNeverReceivedAndALateStartIsRefused() async throws {
    let (root, journal) = try executionJournal("abandon-fence")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe()
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/echo", "late"])
    let digest = try spec.digest()

    let fenced = try await engine.abandon(executionID: id, kind: .exec, requestDigest: digest)
    #expect(fenced.state == .failed && fenced.reason == .startFailed)
    #expect(fenced.exitCode == nil && fenced.signal == nil && fenced.observedAt != nil)
    let record = try #require(journal.records.last)
    #expect(record.kind == "execution-abandoned")
    #expect(record.payload == [
        "executionId": id, "requestDigest": digest, "kind": "exec",
        "reason": "start_failed", "observedAt": fenced.observedAt!,
    ])

    // The start that arrives later is answered, and nothing starts.
    let late = try await engine.start(executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(late.state == .failed && late.reason == .startFailed && late.observedAt == fenced.observedAt)
    #expect(try await engine.query(executionID: id, requestDigest: digest).state == .failed)
    #expect(await backend.counts() == (0, 0))

    // Across a worker restart, too: the journal holds the fence, never an intent.
    let recoveredBackend = ExecutionBackendProbe()
    let recovered = try WorkerExecutionEngine(journal: try reopened(root), backend: recoveredBackend)
    let afterRestart = try await recovered.start(
        executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(afterRestart.state == .failed && afterRestart.reason == .startFailed)
    #expect(await recoveredBackend.counts() == (0, 0))
    #expect(!journal.records.contains { $0.kind == "execution-intent" })

    // A different request under the same ID is refused, as for a start.
    let other = WorkerExecutionSpec(argv: ["/bin/echo", "other"])
    await #expect(throws: WorkerError.self) {
        try await engine.start(executionID: id, kind: .exec, requestDigest: try other.digest(), spec: other)
    }
    await #expect(throws: WorkerError.self) {
        try await engine.abandon(executionID: id, kind: .primary, requestDigest: digest)
    }
}

@Test func abandonOfAReceivedExecutionIsAQueryAndChangesNothing() async throws {
    let cases: [(GuestExecutionObservation, WorkerExecutionState)] = [
        (.unknown, .pending),
        (.running(observedAt: "2027-01-01T00:00:01.000Z"), .running),
        (.exited(code: 3, observedAt: "2027-01-01T00:00:02.000Z"), .completed),
    ]
    for (observation, expected) in cases {
        let (root, journal) = try executionJournal("abandon-known")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = ExecutionBackendProbe(start: observation, query: observation)
        let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
        let id = UUID().uuidString.lowercased()
        let spec = WorkerExecutionSpec(argv: ["/bin/true"])
        let digest = try spec.digest()
        _ = try await engine.start(executionID: id, kind: .exec, requestDigest: digest, spec: spec)
        let before = journal.records.count
        let answer = try await engine.abandon(executionID: id, kind: .exec, requestDigest: digest)
        #expect(answer.state == expected, "\(observation)")
        #expect(answer.reason != .startFailed)
        #expect(!journal.records.contains { $0.kind == "execution-abandoned" })
        #expect(journal.records.count == before)
        #expect(await backend.counts().0 == 1)
        // A conflicting identity is refused, never fenced.
        await #expect(throws: WorkerError.self) {
            try await engine.abandon(executionID: id, kind: .exec, requestDigest: String(repeating: "0", count: 64))
        }
    }
}

@Test func cancelOfAnExecutionNeverReceivedFencesItWithoutAskingTheGuest() async throws {
    let (root, journal) = try executionJournal("cancel-fence")
    defer { try? FileManager.default.removeItem(at: root) }
    let backend = ExecutionBackendProbe()
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/sleep", "100"])
    let digest = try spec.digest()
    let cancelled = try await engine.cancel(executionID: id, kind: .exec, requestDigest: digest)
    #expect(cancelled.state == .failed && cancelled.reason == .cancelled)
    #expect(await backend.cancellationCount() == 0)
    #expect(journal.records.last?.payload["reason"] == "cancelled")
    let late = try await engine.start(executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(late.state == .failed && late.reason == .cancelled)
    #expect(await backend.counts().0 == 0)
    let recovered = try WorkerExecutionEngine(journal: try reopened(root), backend: ExecutionBackendProbe())
    #expect(try await recovered.query(executionID: id, requestDigest: digest).reason == .cancelled)
}

/// Exactly one of a start and an abandon of the same ID wins, however they
/// interleave. Launched in a random order; with a stream hub, a start
/// suspends while it registers, and an abandon can fence it there.
@Test func abandonRacingAStartNeverBothStartsAndFences() async throws {
    for withHub in [false, true] {
        let (root, journal) = try executionJournal("abandon-race")
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = withHub ? try ExecutionStreamHub(runID: "run-execution") : nil
        let backend = ExecutionBackendProbe(start: .exited(code: 0, observedAt: "2027-01-01T00:00:01.000Z"))
        let engine = try WorkerExecutionEngine(journal: journal, backend: backend, streamHub: hub)
        let spec = WorkerExecutionSpec(argv: ["/bin/true"])
        let digest = try spec.digest()
        var started = 0
        var fencedFirst = 0
        var fencedWhileRegistering = 0
        for _ in 0..<150 {
            let id = UUID().uuidString.lowercased()
            let abandonFirst = Bool.random()
            let (startAnswer, abandonAnswer) = try await withThrowingTaskGroup(
                of: (Bool, WorkerExecutionStatus).self
            ) { group in
                let launches: [Bool] = abandonFirst ? [false, true] : [true, false]
                for isStart in launches {
                    group.addTask {
                        isStart
                            ? (true, try await engine.start(
                                executionID: id, kind: .exec, requestDigest: digest, spec: spec))
                            : (false, try await engine.abandon(
                                executionID: id, kind: .exec, requestDigest: digest))
                    }
                }
                var answers: [Bool: WorkerExecutionStatus] = [:]
                for try await (isStart, answer) in group { answers[isStart] = answer }
                return (answers[true]!, answers[false]!)
            }
            let intents = journal.records.filter { $0.kind == "execution-intent" && $0.payload["executionId"] == id }
            let fences = journal.records.filter { $0.kind == "execution-abandoned" && $0.payload["executionId"] == id }
            #expect(intents.count + fences.count == 1, "\(id): \(intents.count) intents, \(fences.count) fences")
            if fences.isEmpty {
                started += 1
                #expect(startAnswer.state == .completed && abandonAnswer.reason != .startFailed)
                continue
            }
            #expect(startAnswer.state == .failed && startAnswer.reason == .startFailed)
            #expect(abandonAnswer == startAnswer)
            // A stream the start registered before it lost ends with the result.
            if let hub, (try? await hub.snapshot(executionID: id)) != nil {
                fencedWhileRegistering += 1
                let attachment = try await hub.attach(
                    executionID: id, expectedRunID: "run-execution", afterSequence: nil, wantsWrite: false)
                let events = try await hub.pull(subscriberID: attachment.subscriberID)
                _ = await hub.detach(subscriberID: attachment.subscriberID)
                #expect(events.contains(.result(startAnswer)))
            } else {
                fencedFirst += 1
            }
        }
        #expect(await backend.counts().0 == started)
        #expect(started + fencedFirst + fencedWhileRegistering == 150)
        // Each path was taken. Without a hub, a start that runs first can't
        // be overtaken; with one, it can be while it registers.
        if withHub {
            #expect(fencedWhileRegistering > 0, "started \(started), fenced first \(fencedFirst)")
        } else {
            #expect(started > 0 && fencedFirst > 0, "started \(started), fenced first \(fencedFirst)")
        }
        // The journal recovers: no ID has both records.
        _ = try WorkerExecutionEngine(journal: try reopened(root), backend: ExecutionBackendProbe())
    }
}

@Test func theEndpointServesAbandonOnlyWithoutASpec() async throws {
    let (root, journal) = try executionJournal("endpoint-abandon")
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try WorkerExecutionEngine(journal: journal, backend: ExecutionBackendProbe())
    let authenticator = try ReconnectAuthenticator(secret: Data(repeating: 0x3c, count: 32), runID: "run-execution")
    let endpoint = WorkerExecutionEndpoint(
        runID: "run-execution", workerInstanceID: "worker-execution",
        engine: engine, authenticator: authenticator)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/true"])
    let digest = try spec.digest()
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func request(_ spec: WorkerExecutionSpec?) -> (WorkerExecutionRequest, String) {
        let nonce = ReconnectAuthenticator.makeNonce()
        return (WorkerExecutionRequest(
            operation: "execution-abandon", runId: "run-execution", executionId: id,
            kind: .exec, requestDigest: digest, nonce: nonce,
            proof: authenticator.executionProof(
                operation: "execution-abandon", executionID: id,
                kind: .exec, requestDigest: digest, nonce: nonce), spec: spec), nonce)
    }
    let (withSpec, _) = request(spec)
    await #expect(throws: WorkerError.self) { try await endpoint.handle(encoder.encode(withSpec)) }
    #expect(journal.records.isEmpty)
    let (plain, nonce) = request(nil)
    let response = try JSONDecoder().decode(
        WorkerExecutionResponse.self, from: try await endpoint.handle(encoder.encode(plain)))
    #expect(authenticator.verifyExecutionResponse(response, nonce: nonce))
    #expect(response.status.state == .failed && response.status.reason == .startFailed)
    #expect(response.protocolVersion == WorkerProtocolVersion(major: 1, minor: 2))
}

// C15: the result of a guest wrapper that has exited is read again before
// it is given up; an unreadable or invalid result is nil (the worker then
// stops the VM, and the manager records the execution lost).
@Test func aWrappersResultIsReadAgainBeforeItIsGivenUp() async throws {
    let at = "2027-01-01T00:00:02.000Z"
    actor Reads {
        var count = 0
        func next(_ answers: [Result<Data, Error>]) throws -> Data {
            defer { count += 1 }
            return try answers[min(count, answers.count - 1)].get()
        }
    }
    let gone = WorkerError.backend("no such file")
    // Read on the second try.
    let late = Reads()
    #expect(await ContainerizationBackend.guestResult(observedAt: at) {
        try await late.next([.failure(gone), .success(Data("v1 exit 3\n".utf8))])
    } == .exited(code: 3, observedAt: at))
    // Never readable: given up after three tries.
    let never = Reads()
    #expect(await ContainerizationBackend.guestResult(observedAt: at) {
        try await never.next([.failure(gone)])
    } == nil)
    #expect(await never.count == 3)
    // Read, but not a result (a damaged file): given up at once.
    let damaged = Reads()
    #expect(await ContainerizationBackend.guestResult(observedAt: at) {
        try await damaged.next([.success(Data("v1 exit\n".utf8))])
    } == nil)
    #expect(await damaged.count == 1)
}

// MARK: C43 (#427): a run's journal no longer fills

private func smallJournal(_ name: String, limit: Int) throws -> (URL, WorkerJournal) {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(
        "kw1-\(name)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    return (root, try WorkerJournal(
        url: root.appendingPathComponent("events.jsonl"),
        runID: "run-execution", workerID: "worker-execution", limit: limit))
}

/// Appends filler records until the journal refuses one; returns how many fit.
private func fill(_ journal: WorkerJournal) throws -> Int {
    var count = 0
    while true {
        do {
            _ = try journal.append(
                kind: "serial-observed", payload: ["note": String(repeating: "x", count: 200)],
                durable: false)
            count += 1
        } catch WorkerError.journalFull { return count }
    }
}

@Test func aStartThatCantBeJournaledAnswersStartFailedAtOnce() async throws {
    let (root, journal) = try smallJournal("full", limit: 16384)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(try fill(journal) > 0)
    let backend = ExecutionBackendProbe()
    let engine = try WorkerExecutionEngine(journal: journal, backend: backend)
    let id = UUID().uuidString.lowercased()
    let spec = WorkerExecutionSpec(argv: ["/bin/true"])
    let digest = try spec.digest()
    let result = try await engine.start(executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(result.state == .failed && result.reason == .startFailed && result.observedAt != nil)
    #expect(await backend.counts() == (0, 0), "nothing was asked of the guest")
    #expect(!journal.records.contains { $0.kind == "execution-intent" })
    // The same start again gets the same answer, and still nothing starts.
    let again = try await engine.start(executionID: id, kind: .exec, requestDigest: digest, spec: spec)
    #expect(again.state == .failed && again.observedAt == result.observedAt)
    #expect(await backend.counts() == (0, 0))
}

@Test func releasedBlocksDontCountAgainstTheJournalsLimit() throws {
    let (root, journal) = try smallJournal("released", limit: 16384)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try fill(journal)
    let url = root.appendingPathComponent("events.jsonl")
    let descriptor = open(url.path, O_RDWR | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    var info = stat()
    try #require(fstat(descriptor, &info) == 0)
    // What the manager does once it has stored the records: whole blocks freed.
    let freed = Int64(info.st_size) / 4096 * 4096
    try #require(punchHole(descriptor, offset: 0, length: freed) == 0)
    let second = try fill(journal)
    #expect(second >= first / 2, "the freed space is used again (\(first), then \(second))")
    try #require(fstat(descriptor, &info) == 0)
    #expect(Int(info.st_size) > 16384, "the file is longer than the limit; only stored blocks count")
}

@Test func appendedRecordsKeptInMemoryAreBounded() throws {
    let (root, journal) = try smallJournal("memory", limit: 4 << 20)
    defer { try? FileManager.default.removeItem(at: root) }
    for index in 1...(WorkerJournal.recentRecords + 600) {
        _ = try journal.append(kind: "serial-observed", payload: ["n": "\(index)"], durable: false)
    }
    #expect(journal.records.count <= WorkerJournal.recentRecords)
    #expect(journal.records.last?.payload["n"] == "\(WorkerJournal.recentRecords + 600)")
    #expect(journal.highWater == UInt64(WorkerJournal.recentRecords + 600))
}
