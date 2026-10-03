import Darwin
import Foundation
import KoalaAPI
import KoalaWorker
import Testing
@testable import KoalaManager

@Test func workerStreamClientAuthenticatesAndTranslatesWireFrames() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw02c-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let socket = root.appendingPathComponent("stream.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
    defer {
        Darwin.close(listener)
        _ = unlink(socket.path)
    }
    let runID = "run-worker-stream"
    let workerID = "worker-1"
    let executionID = UUID().uuidString.lowercased()
    let secret = Data(repeating: 0x5a, count: 32)
    let hub = try ExecutionStreamHub(runID: runID)
    try await hub.register(executionID: executionID, mode: .pipes)
    _ = try await hub.append(
        executionID: executionID, channel: .stdout,
        bytes: Data([0, 1, 2, 255]))
    let endpoint = WorkerStreamEndpoint(
        runID: runID, workerInstanceID: workerID,
        authenticator: try ReconnectAuthenticator(secret: secret, runID: runID),
        hub: hub)
    let server = try WorkerStreamServer(
        inheritedListener: listener, endpoint: endpoint, hub: hub)
    let serving = Task { try await server.serveOne() }
    let handle = ManagedWorkerHandle(
        runID: runID, workerInstanceID: workerID, pid: getpid(),
        processStartIdentity: "test", controlSocket: root.appendingPathComponent("control.sock"),
        journal: root.appendingPathComponent("journal"), reconnectSecret: secret,
        streamSocket: socket)
    let session = try await UnixWorkerStreamClient().connect(
        handle, executionID: executionID, afterSequence: nil, wantsWrite: false)
    try await serving.value

    guard case .text(let attached) = try await session.attached() else {
        Issue.record("attached response was not text")
        return
    }
    let attachedObject = try #require(
        JSONSerialization.jsonObject(with: attached) as? [String: Any])
    #expect(attachedObject["type"] as? String == "attached")
    #expect(attachedObject["executionId"] as? String == executionID)
    #expect(attachedObject["write"] as? Bool == false)

    let outputs = try await session.poll()
    guard case .binary(let frame) = try #require(outputs.first) else {
        Issue.record("worker output was not binary")
        return
    }
    #expect(frame.count == 13)
    #expect(frame[frame.startIndex] == ExecutionStreamChannel.stdout.rawValue)
    #expect(Array(frame.suffix(4)) == [0, 1, 2, 255])
    await session.detach()
}

@Test func workerStreamClientRejectsMismatchedAcknowledgement() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw02a-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let socket = root.appendingPathComponent("stream.sock")
    let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
    defer { Darwin.close(listener); _ = unlink(socket.path) }
    let runID = "run-bad-ack"
    let workerID = "worker-bad-ack"
    let executionID = UUID().uuidString.lowercased()
    let secret = Data(repeating: 0x6b, count: 32)
    let hub = try ExecutionStreamHub(runID: runID)
    try await hub.register(executionID: executionID, mode: .pipes)
    let endpoint = WorkerStreamEndpoint(
        runID: runID, workerInstanceID: workerID,
        authenticator: try ReconnectAuthenticator(secret: secret, runID: runID),
        hub: hub)
    let fakeWorker = Task.detached {
        let connection = Darwin.accept(listener, nil, nil)
        guard connection >= 0 else { throw POSIXError(.ECONNABORTED) }
        defer { Darwin.close(connection) }
        let request = try WorkerControlServer.readFrame(connection)
        let (response, attachment) = try await endpoint.attach(request)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try WorkerControlServer.writeFrame(try encoder.encode(response), to: connection)
        let command = try WorkerStreamFrameCodec.decodeClient(
            WorkerControlServer.readFrame(connection))
        guard command == .poll else { throw POSIXError(.EPROTO) }
        try WorkerControlServer.writeFrame(
            try WorkerStreamFrameCodec.encodeServer(.acknowledgement(2)),
            to: connection)
        _ = await hub.detach(subscriberID: attachment.subscriberID)
    }
    let handle = ManagedWorkerHandle(
        runID: runID, workerInstanceID: workerID, pid: getpid(),
        processStartIdentity: "test", controlSocket: root.appendingPathComponent("control.sock"),
        journal: root.appendingPathComponent("journal"), reconnectSecret: secret,
        streamSocket: socket)
    let session = try await UnixWorkerStreamClient().connect(
        handle, executionID: executionID, afterSequence: nil, wantsWrite: false)
    await #expect(throws: ManagerError.self) { try await session.poll() }
    try await fakeWorker.value
    await session.detach()
}
