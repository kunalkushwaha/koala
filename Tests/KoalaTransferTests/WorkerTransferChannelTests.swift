import Crypto
import KoalaSystem
import Foundation
import KoalaAPI
@_spi(Testing) import KoalaCore
import KoalaWorker
import Testing
@testable import KoalaTransfer
@testable import KoalaTransferHost

private let createdAt = "2026-10-04T00:00:00.000Z"
private let secret = Data(repeating: 0x42, count: 32)

private func prefixed(_ body: Data) -> Data {
    let n = UInt32(body.count)
    return Data([UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]) + body
}

/// A guest agent written against the reference receiver, speaking the
/// agent's binary framing through `TransferAgentCodec`.
private actor ReferenceAgent: GuestTransferProcess {
    private var receiver: TransferReceiver?
    private var pending = Data()
    private var output: [Data] = []
    private var readers: [CheckedContinuation<Data?, Never>] = []
    private var ended = false
    var received: [TransferFrame] = []
    var cancelled = false

    init(receiving limits: (Int64, Int64, Int64)) {
        receiver = TransferReceiver(maxEntries: limits.0, maxTotalBytes: limits.1,
                                    maxEntryBytes: limits.2)
    }

    init(sending frames: [TransferFrame]) {
        output = frames.map { prefixed(try! TransferAgentCodec.encode($0)) }
        receiver = nil
    }

    func write(_ data: Data) async throws {
        guard !ended else { throw FileTransferServiceError.channelLost }
        pending.append(data)
        while pending.count >= 4 {
            let header = [UInt8](pending.prefix(4))
            let length = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            guard pending.count >= 4 + length else { return }
            let body = Data(pending.dropFirst(4).prefix(length))
            pending = Data(pending.dropFirst(4 + length))
            handle(body)
        }
    }

    private func handle(_ body: Data) {
        if body.first == 5 { cancelled = true; reply(.error(code: "TRANSFER_CANCELLED")); end(); return }
        if body == Data([4]) {
            if let receiver { reply(ack(receiver)) }
            return
        }
        guard let frame = try? TransferAgentCodec.decode(body) else {
            reply(.error(code: "TRANSFER_PROTOCOL")); end(); return
        }
        received.append(frame)
        guard var receiver else { return } // a sending agent ignores credit
        if case .query = frame { reply(ack(receiver)); return }
        do { try receiver.accept(frame) } catch let error as TransferError {
            reply(.error(code: error.code)); end(); return
        } catch { return }
        self.receiver = receiver
        reply(ack(receiver))
        if case .manifest(let digest, _, _) = frame { reply(.manifestAck(digest: digest)); end() }
    }

    private func ack(_ receiver: TransferReceiver) -> TransferFrame {
        .ack(bytes: receiver.transferOffset, entries: Int64(receiver.entries.count))
    }

    private func reply(_ frame: TransferFrame) {
        let data = prefixed(try! TransferAgentCodec.encode(frame))
        if let reader = readers.first { readers.removeFirst(); reader.resume(returning: data) }
        else { output.append(data) }
    }

    private func end() {
        ended = true
        if output.isEmpty { let pending = readers; readers = []; pending.forEach { $0.resume(returning: nil) } }
    }

    func closeInput() async { reply(.error(code: "TRANSFER_CHANNEL_LOST")); end() }

    func read() async throws -> Data? {
        if !output.isEmpty {
            let data = output.removeFirst()
            if output.isEmpty, receiver == nil { ended = true }
            return data
        }
        if ended { return nil }
        return await withCheckedContinuation { readers.append($0) }
    }

    func kill() async { end() }
    func wait() async -> Int32? { 0 }
}

private actor AgentBackend: GuestTransferBackend {
    var agents: [ReferenceAgent] = []
    var arguments: [[String]] = []
    let sending: [TransferFrame]?

    init(sending: [TransferFrame]? = nil) { self.sending = sending }

    func startTransferAgent(arguments: [String]) async throws -> any GuestTransferProcess {
        self.arguments.append(arguments)
        let agent = sending.map { ReferenceAgent(sending: $0) }
            ?? ReferenceAgent(receiving: (Int64(arguments[4])!, Int64(arguments[5])!, Int64(arguments[6])!))
        agents.append(agent)
        return agent
    }

    var ran: [[String]] = []
    var record: Data?
    func setRecord(_ value: Data?) { record = value }

    func runTransferAgent(arguments: [String]) async throws -> Int32 { ran.append(arguments); return 0 }
    func readTransferRecord(transferID: String) async throws -> Data? { record }
}

private struct Rig {
    let root: URL
    let socketRoot: URL
    let store: StateStore
    let backend: AgentBackend
    let accept: Task<Void, Never>
    let listener: Int32
    let vmID = "vm-channel"
    let runID = "2b0c4d1e-0000-4000-8000-000000000001"

    init(backend: AgentBackend) async throws {
        self.backend = backend
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w04a2b1-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketRoot = URL(fileURLWithPath: "/tmp/kt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: socketRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        store = try StateStore(root: root)
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{}".utf8), imageDigest: "sha256:i", runtimeDigest: "sha256:r",
            profileID: "lean", operationID: "create", createdAt: createdAt))
        _ = try await store.completeCreation(vmID: vmID, operationID: "create", completedAt: createdAt)
        _ = try await store.beginAdmittedRun(RunCreation(
            id: runID, vmID: vmID, operationID: "start", ownerInstanceID: "worker",
            ownerPID: 1, ownerStartIdentity: "1:1", createdAt: createdAt, leases: [],
            reservations: [
                RunReservation(id: "m", kind: .guestMemory, bytes: 1),
                RunReservation(id: "o", kind: .hostOverhead, bytes: 1),
                RunReservation(id: "g", kind: .diskGrowth, bytes: 1),
            ]),
            capacity: AdmissionCapacity(
                physicalMemoryBytes: 10, memoryReserveBytes: 0, filesystemCapacityBytes: 10,
                filesystemAvailableBytes: 10, diskReserveBytes: 0))
        _ = try await store.markRunReady(runID: runID, ownerInstanceID: "worker", completedAt: createdAt)
        let socket = socketRoot.appendingPathComponent("stream.sock")
        listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
        let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
        let hub = try ExecutionStreamHub(runID: runID)
        let server = try WorkerStreamServer(
            inheritedListener: listener,
            endpoint: WorkerStreamEndpoint(runID: runID, workerInstanceID: "worker-1",
                                           authenticator: authenticator, hub: hub),
            hub: hub,
            transfers: WorkerTransferEndpoint(runID: runID, workerInstanceID: "worker-1",
                                              authenticator: authenticator, backend: backend))
        accept = Task.detached {
            while !Task.isCancelled { try? await server.serveOne() }
        }
    }

    func service(secret: Data = secret, worker: String = "worker-1") -> FileTransferService {
        let socket = socketRoot.appendingPathComponent("stream.sock")
        let runID = self.runID
        let opener = WorkerTransferChannelOpener { _, _ in
            WorkerTransferTarget(streamSocket: socket, reconnectSecret: secret, runID: runID,
                                 workerInstanceID: worker)
        }
        return FileTransferService(store: store, channels: opener)
    }

    func opener() -> WorkerTransferChannelOpener {
        let socket = socketRoot.appendingPathComponent("stream.sock")
        let runID = self.runID
        return WorkerTransferChannelOpener { _, _ in
            WorkerTransferTarget(streamSocket: socket, reconnectSecret: secret, runID: runID,
                                 workerInstanceID: "worker-1")
        }
    }

    func server(maximumStreams: Int = 8,
                detachedGrace: Duration = FileTransferStreamAttacher.defaultDetachedGrace) -> FileTransferServer {
        FileTransferServer(store: store, channels: opener(), maximumStreams: maximumStreams,
                           detachedGrace: detachedGrace)
    }

    func body(_ direction: String) -> Data {
        Data("""
        {"runId":"\(runID)","direction":"\(direction)","guestPath":"/work/in",
         "limits":{"maxEntries":10,"maxTotalBytes":1048576,"maxEntryBytes":1048576},
         "replacement":"replace"}
        """.utf8)
    }

    func remove() {
        accept.cancel(); close(listener)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: socketRoot)
    }
}

private func tree() -> [TransferFrame] {
    let data = Data((0..<150_000).map { UInt8($0 % 251) })
    let digest = "sha256:" + SHA256Hex.of(data)
    let entries = [TransferEntry(path: "d", type: .directory, mode: 0o755),
                   TransferEntry(path: "d/a", type: .regular, mode: 0o644,
                                 size: Int64(data.count), sha256: digest),
                   TransferEntry(path: "d/l", type: .symlink, mode: 0o777, target: "a")]
    var frames: [TransferFrame] = [.entry(entries[0]), .entry(entries[1])]
    var offset = 0
    while offset < data.count {
        let chunk = data[offset..<min(offset + 65_536, data.count)]
        frames.append(.content(transferOffset: Int64(offset), entryOffset: Int64(offset), bytes: Data(chunk)))
        offset += chunk.count
    }
    frames.append(.entry(entries[2]))
    frames.append(.manifest(digest: TransferManifest.digest(entries), entries: 3, bytes: Int64(data.count)))
    return frames
}

private enum SHA256Hex {
    static func of(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private func waitFor(_ service: FileTransferService, _ id: String,
                     _ state: FileTransferState) async throws -> FileTransferRecord {
    for _ in 0..<600 {
        let record = try await service.status(id: id)
        if record.state == state || record.state.isTerminal { return record }
        try await Task.sleep(for: .milliseconds(5))
    }
    return try await service.status(id: id)
}

@Test func codecRoundTripsEveryFrameAndRejectsMalformedBodies() throws {
    var frames = tree()
    // Host-only frames (query, cancel) have fixed encodings and never decode.
    #expect(try TransferAgentCodec.encode(.query) == Data([4]))
    frames += [.ack(bytes: 5, entries: 2),
               .manifestAck(digest: "sha256:" + String(repeating: "0a", count: 32)),
               .entry(TransferEntry(path: "e", type: .regular, mode: 0o600, size: 0,
                                    sha256: "sha256:" + String(repeating: "f", count: 64)))]
    for frame in frames {
        #expect(try TransferAgentCodec.decode(try TransferAgentCodec.encode(frame)) == frame)
    }
    // Agent errors decode; the host's cancel is the single byte 5.
    #expect(try TransferAgentCodec.decode(Data([0x83]) + Data("TRANSFER_EXISTS".utf8))
        == .error(code: "TRANSFER_EXISTS"))
    #expect(try TransferAgentCodec.encode(.error(code: "TRANSFER_CANCELLED")) == Data([5]))
    let zeros = { (count: Int) -> Data in Data(count: count) }
    var malformed: [Data] = [Data(), Data([1, 0]), Data([9])]
    malformed.append(Data([2]) + zeros(16))
    malformed.append(Data([3]) + zeros(47))
    malformed.append(Data([0x81]) + zeros(15))
    malformed.append(Data([0x83]))
    malformed.append(Data([0x83]) + Data("bad code".utf8))
    malformed.append(Data([0x83]) + Data(repeating: 65, count: 65))
    malformed.append(Data([1, 7]) + zeros(48))
    for bad in malformed {
        #expect(throws: TransferError.self, "\([UInt8](bad.prefix(4)))") {
            _ = try TransferAgentCodec.decode(bad)
        }
    }
    #expect(throws: TransferError.self) {
        _ = try TransferAgentCodec.encode(.manifest(digest: "md5:x", entries: 1, bytes: 1))
    }
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<2_000 {
        let data = Data((0..<Int.random(in: 0...120, using: &generator)).map { _ in
            UInt8.random(in: 0...255, using: &generator) })
        do { _ = try TransferAgentCodec.decode(data) } catch is TransferError {} catch {
            Issue.record("unexpected \(error)")
        }
    }
}

@Test func toGuestCompletesThroughTheAuthenticatedWorkerRelay() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let service = rig.service()
    let id = try await service.create(vmID: rig.vmID, body: rig.body("to-guest"), idempotencyKey: nil)
        .transfer.id
    _ = try await service.openToGuest(id: id, runID: rig.runID)
    for frame in tree() { try await service.pushToGuest(id: id, frame: frame) }
    let done = try await waitFor(service, id, .completed)
    #expect(done.state == .completed && done.acknowledgedBytes == 150_000)
    #expect(done.manifestDigest != nil)
    #expect(await rig.backend.arguments == [["receive", "/work/in", "replace", id, "10",
                                             "1048576", "1048576", "/var/lib/koala/transfers"]])
}

@Test func fromGuestCompletesThroughTheWorkerRelay() async throws {
    let frames = tree()
    let rig = try await Rig(backend: AgentBackend(sending: frames)); defer { rig.remove() }
    let service = rig.service()
    let id = try await service.create(vmID: rig.vmID, body: rig.body("from-guest"), idempotencyKey: nil)
        .transfer.id
    try await service.openFromGuest(id: id, runID: rig.runID)
    var manifest = ""
    for _ in frames {
        let frame = try await service.nextFromGuest(id: id)
        if case .content(let offset, _, let bytes) = frame {
            try await service.acknowledgeFromGuest(id: id, frame: .ack(bytes: offset + Int64(bytes.count), entries: 2))
        }
        if case .manifest(let digest, _, _) = frame { manifest = digest }
    }
    try await service.acknowledgeFromGuest(id: id, frame: .manifestAck(digest: manifest))
    let done = try await service.status(id: id)
    #expect(done.state == .completed && done.manifestDigest == manifest)
    #expect(await rig.backend.arguments.first?.first == "send")
}

@Test func unauthenticatedOrMisdirectedOpenStartsNoAgent() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    for service in [rig.service(secret: Data(repeating: 1, count: 32)),
                    rig.service(worker: "worker-other")] {
        let id = try await service.create(vmID: rig.vmID, body: rig.body("to-guest"), idempotencyKey: nil)
            .transfer.id
        await #expect(throws: (any Error).self) {
            _ = try await service.openToGuest(id: id, runID: rig.runID)
        }
        #expect(try await service.status(id: id).state == .pending)
    }
    // A wrong secret is refused before any agent starts; a wrong worker
    // identity is caught by the client after the worker accepted the attach.
    #expect(await rig.backend.arguments.count <= 1)
}

@Test func cancelReachesTheAgentAsACancelFrame() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let service = rig.service()
    let id = try await service.create(vmID: rig.vmID, body: rig.body("to-guest"), idempotencyKey: nil)
        .transfer.id
    _ = try await service.openToGuest(id: id, runID: rig.runID)
    try await service.pushToGuest(id: id, frame: tree()[0])
    _ = try await waitFor(service, id, .streaming)
    let cancelled = try await service.cancel(id: id)
    #expect(cancelled.state == .cancelled)
    var sawCancel = false
    for _ in 0..<200 {
        if let agent = await rig.backend.agents.first, await agent.cancelled {
            sawCancel = true
            break
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(sawCancel, "the agent received the cancel frame")
}

// MARK: Client stream (W04A2B2)

private func streamRequest(_ id: String, runID: String, query: [String: String]? = nil,
                           method: String = "GET") -> APIRequest {
    APIRequest(method: method, path: "/v1/file-transfers/\(id)/stream",
               query: query ?? ["runId": runID])
}

private func object(_ output: LocalWebSocketOutbound) -> [String: Any] {
    guard case .text(let data) = output,
          let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return value
}

private func rejection(_ result: LocalWebSocketAttachResult) -> (Int, String)? {
    guard case .rejected(let response) = result,
          let body = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
          let error = body["error"] as? [String: Any], let code = error["code"] as? String
    else { return nil }
    return (response.status, code)
}

private func session(_ result: LocalWebSocketAttachResult) throws -> any LocalWebSocketSession {
    guard case .accepted(let value) = result else {
        throw FileTransferServiceError.invalidRequest("rejected \(String(describing: rejection(result)))")
    }
    return value
}

private func send(_ frame: TransferFrame, to session: any LocalWebSocketSession) async throws {
    if case .content = frame { _ = try await session.receive(.binary(frame.encodedContent()!)) }
    else { _ = try await session.receive(.text(try frame.encodedMetadata()!)) }
}

/// Polls until the session finishes; returns every text object it sent.
private func drain(_ session: any LocalWebSocketSession) async throws -> [[String: Any]] {
    var objects: [[String: Any]] = []
    for _ in 0..<600 {
        do {
            objects += try await session.poll().map(object)
        } catch is LocalWebSocketSessionFinished { return objects }
        try await Task.sleep(for: .milliseconds(5))
    }
    return objects
}

@Test func streamAttachIsValidatedAndAdmittedBeforeUpgrade() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let server = rig.server(maximumStreams: 1)
    let id = try await server.service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                             idempotencyKey: nil).transfer.id
    let streams = server.streams
    #expect(rejection(await streams.attach(streamRequest(id, runID: rig.runID, method: "POST")))?.0 == 400)
    #expect(rejection(await streams.attach(streamRequest(id, runID: rig.runID, query: [:])))?.0 == 400)
    #expect(rejection(await streams.attach(streamRequest(
        id, runID: rig.runID, query: ["runId": rig.runID, "cursor": "1"])))?.0 == 400)
    #expect(rejection(await streams.attach(streamRequest(
        UUID().uuidString.lowercased(), runID: rig.runID)))! == (404, "NOT_FOUND"))
    #expect(rejection(await streams.attach(streamRequest(id, runID: "other-run")))! == (409, "STALE_RUN"))
    let first = try session(await streams.attach(streamRequest(id, runID: rig.runID)))
    #expect(rejection(await streams.attach(streamRequest(id, runID: rig.runID)))! == (409, "TRANSFER_ATTACHED"))
    let other = try await server.service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                                idempotencyKey: nil).transfer.id
    #expect(rejection(await streams.attach(streamRequest(other, runID: rig.runID)))! == (429, "TRANSFER_BUSY"))
    _ = try await server.service.cancel(id: other)
    await first.detach()
    #expect(rejection(await streams.attach(streamRequest(other, runID: rig.runID)))! == (409, "TRANSFER_TERMINAL"))
}

@Test func toGuestStreamCompletesAndResumesAfterReattach() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let server = rig.server()
    let id = try await server.service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                             idempotencyKey: nil).transfer.id
    let frames = tree()
    let first = try session(await server.streams.attach(streamRequest(id, runID: rig.runID)))
    #expect(first.maximumBinaryFrameBytes == 65_552)
    let attached = object(try await first.attached())
    #expect(attached["kind"] as? String == "attached" && attached["openEntryPath"] is NSNull)
    for frame in frames.prefix(3) { try await send(frame, to: first) }
    await first.detach()
    let second = try session(await server.streams.attach(streamRequest(id, runID: rig.runID)))
    let resumed = object(try await second.attached())
    #expect(resumed["openEntryPath"] as? String == "d/a")
    #expect(resumed["openEntryOffset"] as? Int == 65_536)
    for frame in frames.dropFirst(3) { try await send(frame, to: second) }
    let outcome = try await drain(second)
    #expect(outcome.contains { $0["kind"] as? String == "ack" })
    let done = try await server.service.status(id: id)
    #expect(outcome.last?["kind"] as? String == "completed"
        && outcome.last?["manifestDigest"] as? String == done.manifestDigest && done.state == .completed,
        "\(outcome) \(done.state) \(done.errorCode ?? "-")")
}

@Test func malformedClientFramesFailTheTransferAndAreReported() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let server = rig.server()
    let id = try await server.service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                             idempotencyKey: nil).transfer.id
    let stream = try session(await server.streams.attach(streamRequest(id, runID: rig.runID)))
    _ = try await stream.receive(.text(Data(#"{"kind":"query"}"#.utf8)))
    let outcome = try await drain(stream)
    #expect(outcome.last?["kind"] as? String == "error" && outcome.last?["code"] as? String == "TRANSFER_PROTOCOL")
    #expect(try await server.service.status(id: id).state == .failed)
}

@Test func fromGuestStreamCompletesAndFailsOnDisconnect() async throws {
    let frames = tree()
    let rig = try await Rig(backend: AgentBackend(sending: frames)); defer { rig.remove() }
    let server = rig.server()
    let id = try await server.service.create(vmID: rig.vmID, body: rig.body("from-guest"),
                                             idempotencyKey: nil).transfer.id
    let stream = try session(await server.streams.attach(streamRequest(id, runID: rig.runID)))
    var received: [LocalWebSocketOutbound] = []
    var manifest: String?
    for _ in 0..<200 where manifest == nil {
        let batch = try await stream.poll()
        received += batch
        for output in batch where object(output)["kind"] as? String == "manifest" {
            manifest = object(output)["digest"] as? String
        }
    }
    let content = received.compactMap { output -> Data? in
        if case .binary(let data) = output { return data } else { return nil }
    }
    #expect(content.count == 3 && manifest != nil)
    _ = try await stream.receive(.text(try TransferFrame.ack(bytes: 150_000, entries: 3).encodedMetadata()!))
    _ = try await stream.receive(.text(try TransferFrame.manifestAck(digest: manifest!).encodedMetadata()!))
    let outcome = try await drain(stream)
    #expect(outcome.last?["kind"] as? String == "completed")
    #expect(try await server.service.status(id: id).state == .completed)

    // A second from-guest transfer whose client leaves fails explicitly.
    let lost = try await server.service.create(vmID: rig.vmID, body: rig.body("from-guest"),
                                               idempotencyKey: nil).transfer.id
    let leaving = try session(await server.streams.attach(streamRequest(lost, runID: rig.runID)))
    _ = try await leaving.poll()
    await leaving.detach()
    let record = try await server.service.status(id: lost)
    #expect(record.state == .failed && record.errorCode == "TRANSFER_CHANNEL_LOST")
}

@Test func workerCapacityRefusalReachesTheClientAsBusy() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let service = rig.service()
    var channels: [any TransferChannel] = []
    for _ in 0..<WorkerTransferEndpoint.maximumActiveTransfers {
        let record = try await service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                              idempotencyKey: nil).transfer
        channels.append(try await rig.opener().open(record))
    }
    let extra = try await service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                         idempotencyKey: nil).transfer
    await #expect(throws: FileTransferServiceError.busy) { _ = try await rig.opener().open(extra) }
    let response = FileTransferRoutes.map(FileTransferServiceError.busy,
                                          APIRequest(method: "GET", path: "/"))
    #expect(response.status == 429)
    for channel in channels { await channel.close() }
}

@Test func restartReconcilesCommitsThroughTheWorkerSocket() async throws {
    let backend = AgentBackend()
    let rig = try await Rig(backend: backend); defer { rig.remove() }
    let service = rig.service()
    func committing() async throws -> String {
        let id = try await service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                          idempotencyKey: nil).transfer.id
        for state in [FileTransferState.streaming, .committing] {
            _ = try await rig.store.advanceFileTransfer(
                id: id, state: state, acknowledgedBytes: 0, acknowledgedEntries: 0, at: createdAt)
        }
        return id
    }
    let published = try await committing()
    let digest = String(repeating: "7c", count: 32)
    await backend.setRecord(Data("v1 committed sha256:\(digest)\n".utf8))
    _ = try await service.recoverInterrupted()
    let done = try await service.status(id: published)
    #expect(done.state == .completed && done.manifestDigest == "sha256:" + digest)

    let unpublished = try await committing()
    await backend.setRecord(nil)
    _ = try await service.recoverInterrupted()
    let failed = try await service.status(id: unpublished)
    #expect(failed.state == .failed && failed.errorCode == "TRANSFER_INTERRUPTED")
    // No agent ran; the worker only settled each transfer.
    #expect(await backend.arguments.isEmpty)
    #expect(await backend.ran == [published, unpublished].map {
        ["recover", "/work/in", $0, "/var/lib/koala/transfers"]
    })

    // A worker that cannot authenticate the manager settles nothing.
    let forged = try await committing()
    await backend.setRecord(Data("v1 committed sha256:\(digest)\n".utf8))
    _ = try await rig.service(secret: Data(repeating: 9, count: 32)).recoverInterrupted()
    #expect(try await service.status(id: forged).state == .failed)
}

// S04A2B2: a to-guest stream whose client never comes back.
@Test func aDetachedPushEndsAfterItsGraceUnlessReattached() async throws {
    let rig = try await Rig(backend: AgentBackend()); defer { rig.remove() }
    let server = rig.server(detachedGrace: .milliseconds(300))
    let frames = tree()
    // Left: abandoned once the grace passes.
    let left = try await server.service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                               idempotencyKey: nil).transfer.id
    let first = try session(await server.streams.attach(streamRequest(left, runID: rig.runID)))
    _ = try await first.attached()
    for frame in frames.prefix(3) { try await send(frame, to: first) }
    await first.detach()
    #expect(try await server.service.status(id: left).state == .streaming)
    try await Task.sleep(for: .milliseconds(900))
    let ended = try await server.service.status(id: left)
    #expect(ended.state == .failed && ended.errorCode == "TRANSFER_CHANNEL_LOST", "\(ended.state)")

    // Reattached within the grace: it continues and completes.
    let back = try await server.service.create(vmID: rig.vmID, body: rig.body("to-guest"),
                                               idempotencyKey: nil).transfer.id
    let one = try session(await server.streams.attach(streamRequest(back, runID: rig.runID)))
    _ = try await one.attached()
    for frame in frames.prefix(3) { try await send(frame, to: one) }
    await one.detach()
    let two = try session(await server.streams.attach(streamRequest(back, runID: rig.runID)))
    _ = try await two.attached()
    try await Task.sleep(for: .milliseconds(900))
    #expect(try await server.service.status(id: back).state == .streaming)
    for frame in frames.dropFirst(3) { try await send(frame, to: two) }
    _ = try await drain(two)
    #expect(try await server.service.status(id: back).state == .completed)
    await two.detach()
    try await Task.sleep(for: .milliseconds(600))
    #expect(try await server.service.status(id: back).state == .completed)
}
