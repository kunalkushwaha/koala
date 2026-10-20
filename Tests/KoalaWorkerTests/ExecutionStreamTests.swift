import KoalaSystem
import Foundation
import Testing
@testable import KoalaWorker

private actor StreamControllerProbe: ExecutionStreamControlling {
    private(set) var inputs: [(String, Data)] = []
    private(set) var eof: [String] = []
    private(set) var resizes: [(String, UInt16, UInt16)] = []
    private(set) var signals: [(String, ExecutionStreamSignal)] = []
    private(set) var failures: [(String, String)] = []
    private let inputDelayNanoseconds: UInt64

    init(inputDelayNanoseconds: UInt64 = 0) {
        self.inputDelayNanoseconds = inputDelayNanoseconds
    }

    func writeInput(executionID: String, bytes: Data) async throws {
        if inputDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: inputDelayNanoseconds)
        }
        inputs.append((executionID, bytes))
    }
    func closeStdin(executionID: String) async throws { eof.append(executionID) }
    func resize(executionID: String, columns: UInt16, rows: UInt16) async throws {
        resizes.append((executionID, columns, rows))
    }
    func signal(executionID: String, signal: ExecutionStreamSignal) async throws {
        signals.append((executionID, signal))
    }
    func failStream(executionID: String, reason: String) async {
        failures.append((executionID, reason))
    }

    func snapshot() -> (Int, Int, Int, Int, Int) {
        (inputs.count, eof.count, resizes.count, signals.count, failures.count)
    }
    func inputBytes() -> Data { inputs.reduce(into: Data()) { $0.append($1.1) } }
}

private actor OutputFailureProbe {
    private(set) var reasons: [String] = []
    func record(_ reason: String) { reasons.append(reason) }
}

@Test func guestExecutionInputAndOutputAdaptersEnforceBoundsAndPreserveChannels() async throws {
    let input = GuestExecutionInput(elementLimit: 2)
    let inputStream = input.stream()
    try input.write(Data("one".utf8))
    try input.write(Data("two".utf8))
    #expect(throws: GuestExecutionIOError.inputBackpressure) {
        try input.write(Data("three".utf8))
    }
    input.finish()
    var inputValues: [Data] = []
    for await value in inputStream { inputValues.append(value) }
    #expect(inputValues == [Data("one".utf8), Data("two".utf8)])
    #expect(throws: GuestExecutionIOError.inputClosed) {
        try input.write(Data("late".utf8))
    }

    let hub = try ExecutionStreamHub(runID: "run-stream")
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    let failure = OutputFailureProbe()
    let pump = GuestExecutionOutputPump(executionID: id, hub: hub) {
        await failure.record($0)
    }
    try pump.writer(channel: .stdout).write(Data("out".utf8))
    try pump.writer(channel: .stderr).write(Data("err".utf8))
    try await pump.flush()
    let attachment = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: false)
    #expect(try await hub.pull(subscriberID: attachment.subscriberID) == [
        .output(.init(sequence: 1, channel: .stdout, bytes: Data("out".utf8))),
        .output(.init(sequence: 2, channel: .stderr, bytes: Data("err".utf8))),
    ])

    let overflowID = UUID().uuidString.lowercased()
    try await hub.register(executionID: overflowID, mode: .pipes)
    let overflow = GuestExecutionOutputPump(
        executionID: overflowID, hub: hub, byteLimit: 2
    ) { await failure.record($0) }
    #expect(throws: GuestExecutionIOError.outputBackpressure) {
        try overflow.writer(channel: .stdout).write(Data("too-large".utf8))
    }
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<32 {
            group.addTask {
                _ = try? overflow.writer(channel: .stderr).write(Data("again".utf8))
            }
        }
    }
    for _ in 0..<50 {
        if (try await hub.snapshot(executionID: overflowID)).failed,
            await failure.reasons == ["bounded output queue overflow"]
        {
            break
        }
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(try await hub.snapshot(executionID: overflowID).failed)
    #expect(await failure.reasons == ["bounded output queue overflow"])
}

@Test func streamDisconnectDuringInputCannotOverlapReplacementWriter() async throws {
    let controller = StreamControllerProbe(inputDelayNanoseconds: 30_000_000)
    let hub = try ExecutionStreamHub(runID: "run-stream", controller: controller)
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    let writer = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: true)
    let input = Task {
        try await hub.writeInput(
            subscriberID: writer.subscriberID, bytes: Data("in-flight".utf8))
    }
    try await Task.sleep(nanoseconds: 5_000_000)
    #expect(await hub.detach(subscriberID: writer.subscriberID))
    await #expect(throws: ExecutionStreamFailure.writerUnavailable) {
        try await hub.attach(
            executionID: id, expectedRunID: "run-stream",
            afterSequence: nil, wantsWrite: true)
    }
    try await input.value
    let replacement = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: true)
    #expect(replacement.writer)
    #expect(await controller.inputBytes() == Data("in-flight".utf8))
}

private func terminal(_ executionID: String) -> WorkerExecutionStatus {
    WorkerExecutionStatus(
        executionId: executionID, requestDigest: String(repeating: "a", count: 64),
        kind: .exec, state: .completed, reason: .exited, exitCode: 0,
        signal: nil, observedAt: "2027-01-01T00:00:00.000Z",
        lastJournalSequence: 9)
}

@Test func streamPreservesRandomizedPipeBytesChannelsAndTerminalOrder() async throws {
    let hub = try ExecutionStreamHub(runID: "run-stream")
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    var expected = Data(), seed: UInt64 = 0x1234abcd
    for index in 0..<100 {
        seed = seed &* 6364136223846793005 &+ 1
        let count = Int(seed % 1500) + 1
        let bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 + index) })
        expected.append(bytes)
        _ = try await hub.append(
            executionID: id, channel: index.isMultiple(of: 2) ? .stdout : .stderr,
            bytes: bytes)
    }
    try await hub.finish(executionID: id, result: terminal(id))
    let attachment = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: false)
    let events = try await hub.pull(subscriberID: attachment.subscriberID)
    var actual = Data(); var channels = Set<ExecutionStreamChannel>()
    for event in events {
        if case .output(let frame) = event {
            actual.append(frame.bytes); channels.insert(frame.channel)
        }
    }
    #expect(actual == expected)
    #expect(channels == [.stdout, .stderr])
    #expect(events.last == .result(terminal(id)))
}

@Test func streamEvictionReturnsExactGapAndStaysWithinBounds() async throws {
    let limits = try ExecutionStreamLimits(
        maximumFrameBytes: 4, retentionBytes: 8, maximumRetainedFrames: 2,
        maximumPullEvents: 8, maximumSubscribersPerExecution: 3,
        maximumSubscribersPerVM: 3, maximumSubscribersPerUser: 3)
    let hub = try ExecutionStreamHub(runID: "run-stream", limits: limits)
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    _ = try await hub.append(
        executionID: id, channel: .stdout, bytes: Data((0..<10).map(UInt8.init)))
    let attachment = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: 0, wantsWrite: false)
    let events = try await hub.pull(subscriberID: attachment.subscriberID)
    #expect(events == [
        .gap(from: 1, through: 1),
        .output(.init(sequence: 2, channel: .stdout, bytes: Data((4..<8).map(UInt8.init)))),
        .output(.init(sequence: 3, channel: .stdout, bytes: Data((8..<10).map(UInt8.init)))),
    ])
    let snapshot = try await hub.snapshot(executionID: id)
    #expect(snapshot.retainedBytes == 6)
    #expect(snapshot.retainedFrames == 2)
    #expect(snapshot.firstAvailableSequence == 2)
}

@Test func streamWriterLeaseDetachInputEOFAndSubscriberBudgetsAreExact() async throws {
    let controller = StreamControllerProbe()
    let limits = try ExecutionStreamLimits(
        maximumFrameBytes: 64, retentionBytes: 128, maximumRetainedFrames: 8,
        maximumPullEvents: 8, maximumSubscribersPerExecution: 3,
        maximumSubscribersPerVM: 3, maximumSubscribersPerUser: 3)
    let hub = try ExecutionStreamHub(
        runID: "run-stream", limits: limits, controller: controller)
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    let writer = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: true)
    _ = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: false)
    await #expect(throws: ExecutionStreamFailure.writerUnavailable) {
        try await hub.attach(
            executionID: id, expectedRunID: "run-stream",
            afterSequence: nil, wantsWrite: true)
    }
    _ = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: false)
    await #expect(throws: ExecutionStreamFailure.subscriberLimit) {
        try await hub.attach(
            executionID: id, expectedRunID: "run-stream",
            afterSequence: nil, wantsWrite: false)
    }
    try await hub.writeInput(
        subscriberID: writer.subscriberID, bytes: Data("once".utf8))
    #expect(await controller.inputBytes() == Data("once".utf8))
    #expect(await hub.detach(subscriberID: writer.subscriberID))
    #expect(await controller.snapshot().1 == 0)
    let replacement = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: true)
    try await hub.closeStdin(subscriberID: replacement.subscriberID)
    try await hub.closeStdin(subscriberID: replacement.subscriberID)
    #expect(await controller.snapshot().1 == 1)
    await #expect(throws: ExecutionStreamFailure.stdinClosed) {
        try await hub.writeInput(
            subscriberID: replacement.subscriberID, bytes: Data("x".utf8))
    }
}

@Test func streamPTYChannelResizeRateAndSignalsAreRestricted() async throws {
    let controller = StreamControllerProbe()
    let limits = try ExecutionStreamLimits(
        maximumFrameBytes: 64, retentionBytes: 128, maximumRetainedFrames: 8,
        maximumPullEvents: 8, maximumSubscribersPerExecution: 2,
        maximumSubscribersPerVM: 2, maximumSubscribersPerUser: 2,
        resizeRatePerSecond: 1, resizeBurst: 1)
    let hub = try ExecutionStreamHub(
        runID: "run-stream", limits: limits, controller: controller)
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pty, nowNanoseconds: 100)
    await #expect(throws: ExecutionStreamFailure.invalidChannel) {
        try await hub.append(
            executionID: id, channel: .stdout, bytes: Data("x".utf8))
    }
    _ = try await hub.append(
        executionID: id, channel: .pty, bytes: Data("x".utf8))
    let writer = try await hub.attach(
        executionID: id, expectedRunID: "run-stream",
        afterSequence: nil, wantsWrite: true)
    try await hub.resize(
        subscriberID: writer.subscriberID, columns: 80, rows: 24,
        nowNanoseconds: 100)
    await #expect(throws: ExecutionStreamFailure.resizeRateLimited) {
        try await hub.resize(
            subscriberID: writer.subscriberID, columns: 81, rows: 24,
            nowNanoseconds: 100)
    }
    try await hub.signal(subscriberID: writer.subscriberID, signal: .interrupt)
    #expect(await controller.snapshot().2 == 1)
    #expect(await controller.snapshot().3 == 1)
}

@Test func streamBinaryCodecRejectsMalformedAndRoundTripsBytes() throws {
    let id = UUID().uuidString.lowercased()
    let result = terminal(id)
    let cases: [WorkerStreamServerFrame] = [
        .output(.init(
            sequence: 0x0102030405060708, channel: .stderr,
            bytes: Data([0, 0xff, 0x80]))),
        .gap(from: 3, through: 99), .result(result), .acknowledgement(5),
    ]
    for value in cases {
        #expect(try WorkerStreamFrameCodec.decodeServer(
            WorkerStreamFrameCodec.encodeServer(value)) == value)
    }
    let commands: [WorkerStreamClientCommand] = [
        .poll, .input(Data([0, 0xff])), .stdinEOF,
        .resize(columns: 200, rows: 50), .signal(.terminate), .detach,
    ]
    for value in commands {
        #expect(try WorkerStreamFrameCodec.decodeClient(
            WorkerStreamFrameCodec.encodeClient(value)) == value)
    }
    #expect(throws: WorkerError.self) {
        try WorkerStreamFrameCodec.decodeClient(Data([1, 2, 1, 0]))
    }
    #expect(throws: WorkerError.self) {
        try WorkerStreamFrameCodec.decodeClient(Data([1, 99]))
    }
    #expect(throws: WorkerError.self) {
        try WorkerStreamFrameCodec.decodeServer(Data([1, 130, 0]))
    }
}

@Test func streamAttachAuthenticationBindsCursorIntentAndRejectsReplay() async throws {
    let secret = Data(repeating: 0x71, count: 32)
    let client = try ReconnectAuthenticator(secret: secret, runID: "run-stream")
    let serverAuth = try ReconnectAuthenticator(secret: secret, runID: "run-stream")
    let hub = try ExecutionStreamHub(runID: "run-stream")
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    let endpoint = WorkerStreamEndpoint(
        runID: "run-stream", workerInstanceID: "worker-stream",
        authenticator: serverAuth, hub: hub)
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerStreamAttachRequest(
        runId: "run-stream", executionId: id, afterSequence: 0,
        wantsWrite: true, nonce: nonce,
        proof: client.streamAttachProof(
            executionID: id, afterSequence: 0, wantsWrite: true, nonce: nonce))
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let (response, attachment) = try await endpoint.attach(encoder.encode(request))
    #expect(attachment.writer)
    #expect(client.verifyStreamAttachResponse(response, nonce: nonce))
    await #expect(throws: WorkerError.replayedNonce) {
        try await endpoint.attach(encoder.encode(request))
    }
    var object = try #require(
        JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
    object["wantsWrite"] = false
    object["nonce"] = ReconnectAuthenticator.makeNonce()
    await #expect(throws: WorkerError.authenticationFailed) {
        try await endpoint.attach(JSONSerialization.data(withJSONObject: object))
    }
}

@Test func streamServerUsesDedicatedAuthenticatedSocketAndConfinesMalformedSession() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(
        "kw2-stream-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let socket = root.appendingPathComponent("stream.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
    defer { close(listener) }
    let secret = Data(repeating: 0x39, count: 32)
    let auth = try ReconnectAuthenticator(secret: secret, runID: "run-stream")
    let hub = try ExecutionStreamHub(runID: "run-stream")
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    _ = try await hub.append(
        executionID: id, channel: .stdout, bytes: Data("socket-output".utf8))
    try await hub.finish(executionID: id, result: terminal(id))
    let endpoint = WorkerStreamEndpoint(
        runID: "run-stream", workerInstanceID: "worker-stream",
        authenticator: auth, hub: hub)
    let server = try WorkerStreamServer(
        inheritedListener: listener, endpoint: endpoint, hub: hub)

    let malformedServe = Task { try await server.serveOne() }
    let malformed = try WorkerControlServer.connect(to: socket)
    try WorkerControlServer.writeFrame(Data([0xff]), to: malformed)
    try await malformedServe.value
    close(malformed)

    let validServe = Task { try await server.serveOne() }
    let connection = try WorkerControlServer.connect(to: socket)
    defer { close(connection) }
    let nonce = ReconnectAuthenticator.makeNonce()
    let request = WorkerStreamAttachRequest(
        runId: "run-stream", executionId: id, afterSequence: nil,
        wantsWrite: false, nonce: nonce,
        proof: auth.streamAttachProof(
            executionID: id, afterSequence: nil, wantsWrite: false, nonce: nonce))
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    try WorkerControlServer.writeFrame(try encoder.encode(request), to: connection)
    let response = try JSONDecoder().decode(
        WorkerStreamAttachResponse.self,
        from: WorkerControlServer.readFrame(connection))
    #expect(auth.verifyStreamAttachResponse(response, nonce: nonce))
    try WorkerControlServer.writeFrame(
        WorkerStreamFrameCodec.encodeClient(.poll), to: connection)
    let output = try WorkerStreamFrameCodec.decodeServer(
        WorkerControlServer.readFrame(connection))
    let result = try WorkerStreamFrameCodec.decodeServer(
        WorkerControlServer.readFrame(connection))
    let ack = try WorkerStreamFrameCodec.decodeServer(
        WorkerControlServer.readFrame(connection))
    #expect(output == .output(.init(
        sequence: 1, channel: .stdout, bytes: Data("socket-output".utf8))))
    #expect(result == .result(terminal(id)))
    #expect(ack == .acknowledgement(1))
    try WorkerControlServer.writeFrame(
        WorkerStreamFrameCodec.encodeClient(.detach), to: connection)
    try await validServe.value
    let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}
