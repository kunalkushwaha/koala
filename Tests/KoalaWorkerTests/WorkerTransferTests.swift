import Foundation
import Testing
@testable import KoalaWorker

private let runID = "run-transfer"
private let secret = Data(repeating: 0x5a, count: 32)
private let transferID = "6f1c2a4e-0000-4000-8000-000000000001"

/// A current, time-prefixed nonce that is distinct per seed.
private func nonce(_ seed: Int) -> String {
    String(ReconnectAuthenticator.makeNonce().prefix(16)) + String(format: "%048x", seed)
}

private func request(
    id: String = transferID, direction: String = "to-guest", path: String = "/work/in",
    seed: Int = 1, authenticator: ReconnectAuthenticator
) -> WorkerTransferAttachRequest {
    var value = WorkerTransferAttachRequest(
        runId: runID, transferId: id, direction: direction, guestPath: path,
        replacement: "fail-if-exists", maxEntries: 10, maxTotalBytes: 100, maxEntryBytes: 100,
        nonce: nonce(seed))
    value.proof = authenticator.transferAttachProof(value)
    return value
}

private func encode(_ value: WorkerTransferAttachRequest) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func prefixed(_ body: [UInt8]) -> Data {
    let n = UInt32(body.count)
    return Data([UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]) + body
}

/// A scripted guest agent.
private actor FakeProcess: GuestTransferProcess {
    var written: [Data] = []
    var inputClosed = false
    var killed = false
    private var output: [Data]
    private var exitOnInputClose: Data?
    private var ended = false
    private var readers: [CheckedContinuation<Data?, Never>] = []
    private var finishWhenDrained: Bool

    init(output: [Data], finish: Bool = true, exitOnInputClose: Data? = nil) {
        self.output = output; finishWhenDrained = finish; self.exitOnInputClose = exitOnInputClose
    }

    func write(_ data: Data) async throws {
        guard !killed else { throw WorkerError.backend("dead") }
        written.append(data)
    }

    func closeInput() async {
        inputClosed = true
        if let frame = exitOnInputClose { emit(frame); end() }
    }

    func read() async throws -> Data? {
        if !output.isEmpty { return output.removeFirst() }
        if finishWhenDrained || ended { return nil }
        return await withCheckedContinuation { readers.append($0) }
    }

    func kill() async { killed = true; end() }

    func wait() async -> Int32? { killed ? 137 : 0 }

    private func emit(_ data: Data) {
        if let reader = readers.first { readers.removeFirst(); reader.resume(returning: data) }
        else { output.append(data) }
    }

    private func end() {
        ended = true
        let pending = readers; readers = []
        pending.forEach { $0.resume(returning: nil) }
    }
}

private actor FakeBackend: GuestTransferBackend {
    var started: [[String]] = []
    var ran: [[String]] = []
    let process: FakeProcess?
    let record: Data?

    init(process: FakeProcess?, record: Data? = nil) {
        self.process = process; self.record = record
    }

    func startTransferAgent(arguments: [String]) async throws -> any GuestTransferProcess {
        started.append(arguments)
        guard let process else { throw WorkerError.backend("no agent") }
        return process
    }

    func runTransferAgent(arguments: [String]) async throws -> Int32 {
        ran.append(arguments); return 0
    }

    func readTransferRecord(transferID: String) async throws -> Data? { record }
}

/// The manager end of a relay.
private actor FakeLink: TransferLink {
    var sent: [Data] = []
    var closed = false
    private var inbound: [Data]
    private let holdOpen: Bool
    private var waiters: [CheckedContinuation<Data, Error>] = []

    init(inbound: [Data], holdOpen: Bool = true) { self.inbound = inbound; self.holdOpen = holdOpen }

    func send(_ body: Data) async throws { sent.append(body) }

    func receive() async throws -> Data {
        if !inbound.isEmpty { return inbound.removeFirst() }
        if !holdOpen || closed { throw WorkerError.backend("eof") }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func close() async {
        closed = true
        let pending = waiters; waiters = []
        pending.forEach { $0.resume(throwing: WorkerError.backend("closed")) }
    }
}

private func endpoint(_ backend: FakeBackend, authenticator: ReconnectAuthenticator)
    -> WorkerTransferEndpoint {
    WorkerTransferEndpoint(runID: runID, workerInstanceID: "worker-1",
                           authenticator: authenticator, backend: backend,
                           exitGraceNanoseconds: 10_000_000)
}

@Test func transferAttachIsAuthenticatedStrictAndReplaySafe() async throws {
    let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
    let worker = endpoint(FakeBackend(process: nil), authenticator: authenticator)
    let valid = request(authenticator: authenticator)
    let (accepted, response) = try await worker.attach(try encode(valid))
    #expect(accepted == valid && response.transferId == transferID)
    let client = try ReconnectAuthenticator(secret: secret, runID: runID)
    #expect(client.verifyTransferAttachResponse(response, nonce: valid.nonce))
    let forged = WorkerTransferAttachResponse(runId: runID, workerInstanceId: "other",
                                          transferId: transferID, nonce: valid.nonce,
                                          proof: response.proof)
    #expect(!client.verifyTransferAttachResponse(forged, nonce: valid.nonce))
    await worker.release(transferID)

    // Replayed nonce, bad proof, other secret, other run, extra key.
    await #expect(throws: WorkerError.replayedNonce) { _ = try await worker.attach(try encode(valid)) }
    var tampered = request(seed: 2, authenticator: authenticator)
    tampered = WorkerTransferAttachRequest(
        runId: runID, transferId: transferID, direction: "to-guest", guestPath: "/etc",
        replacement: "fail-if-exists", maxEntries: 10, maxTotalBytes: 100, maxEntryBytes: 100,
        nonce: tampered.nonce, proof: tampered.proof)
    await #expect(throws: WorkerError.authenticationFailed) { _ = try await worker.attach(try encode(tampered)) }
    let stranger = try ReconnectAuthenticator(secret: Data(repeating: 1, count: 32), runID: runID)
    await #expect(throws: WorkerError.authenticationFailed) {
        _ = try await worker.attach(try encode(request(seed: 3, authenticator: stranger)))
    }
    let otherRun = try ReconnectAuthenticator(secret: secret, runID: "run-other")
    var foreign = WorkerTransferAttachRequest(
        runId: "run-other", transferId: transferID, direction: "to-guest", guestPath: "/w",
        replacement: "replace", maxEntries: 1, maxTotalBytes: 1, maxEntryBytes: 1, nonce: nonce(4))
    foreign.proof = otherRun.transferAttachProof(foreign)
    await #expect(throws: WorkerError.authenticationFailed) { _ = try await worker.attach(try encode(foreign)) }
    var extra = try JSONSerialization.jsonObject(
        with: try encode(request(seed: 5, authenticator: authenticator))) as! [String: Any]
    extra["hostPath"] = "/Users"
    await #expect(throws: WorkerError.authenticationFailed) {
        _ = try await worker.attach(try JSONSerialization.data(withJSONObject: extra))
    }
    // Authenticated but invalid fields.
    for (index, path) in ["relative", "/", "/a/../b", "/a//b", "/a/", "/a\nb", "/a\\b"].enumerated() {
        await #expect(throws: WorkerError.invalidPlan("transfer attach"), "\(path)") {
            _ = try await worker.attach(try encode(request(path: path, seed: 10 + index,
                                                           authenticator: authenticator)))
        }
    }
    await #expect(throws: WorkerError.invalidPlan("transfer attach")) {
        _ = try await worker.attach(try encode(request(id: "NOT-A-UUID", seed: 20,
                                                       authenticator: authenticator)))
    }
}

@Test func transferAttachLimitsActiveTransfers() async throws {
    let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
    let worker = endpoint(FakeBackend(process: nil), authenticator: authenticator)
    _ = try await worker.attach(try encode(request(seed: 30, authenticator: authenticator)))
    await #expect(throws: WorkerError.invalidPhase("transfer busy")) {
        _ = try await worker.attach(try encode(request(seed: 31, authenticator: authenticator)))
    }
    for index in 2...4 {
        let id = String(format: "6f1c2a4e-0000-4000-8000-%012d", index)
        _ = try await worker.attach(try encode(request(id: id, seed: 31 + index,
                                                       authenticator: authenticator)))
    }
    await #expect(throws: WorkerError.invalidPhase("transfer busy")) {
        _ = try await worker.attach(try encode(request(
            id: "6f1c2a4e-0000-4000-8000-000000000009", seed: 40, authenticator: authenticator)))
    }
}

@Test func agentOutputParserSplitsAndRejects() throws {
    var parser = TransferAgentFraming.Parser(allowed: TransferAgentFraming.toGuestAgentTypes)
    let stream = prefixed([0x81] + [UInt8](repeating: 0, count: 16)) + prefixed([0x82] + [UInt8](repeating: 7, count: 32))
    var frames: [Data] = []
    for byte in stream { frames += try parser.append(Data([byte])) }
    #expect(frames.count == 2 && frames[1].count == 33 && !parser.hasPartialFrame)
    for bad in [Data([0, 0, 0, 0]), Data([0, 1, 0x11, 0x71]), prefixed([0x01, 0])] {
        var fresh = TransferAgentFraming.Parser(allowed: TransferAgentFraming.toGuestAgentTypes)
        #expect(throws: WorkerError.self) { _ = try fresh.append(bad) }
    }
    let digest = String(repeating: "ab", count: 32)
    #expect(TransferAgentFraming.committedDigest(Data("v1 committed sha256:\(digest)\n".utf8))
        == Data(repeating: 0xab, count: 32))
    for bad in ["v1 committed sha256:\(digest)", "v1 committed sha256:\(digest.uppercased())\n",
                "v2 committed sha256:\(digest)\n", "v1 committed sha256:zz\(digest.dropFirst(2))\n"] {
        #expect(TransferAgentFraming.committedDigest(Data(bad.utf8)) == nil)
    }
}

@Test func reconcileReportsTheSettledOutcomeWithoutAnAgent() async throws {
    let recover = [["recover", "/work/in", transferID, "/var/lib/koala/transfers"]]
    let digest = String(repeating: "5e", count: 32)
    let committed = FakeBackend(process: FakeProcess(output: []),
                                record: Data("v1 committed sha256:\(digest)\n".utf8))
    let (worker, accepted) = try await attached(direction: "reconcile", seed: 110, committed)
    let link = FakeLink(inbound: [], holdOpen: true)
    await worker.relay(accepted, link: link)
    #expect(await committed.started.isEmpty)
    #expect(await committed.ran == recover)
    #expect(await link.sent == [Data([0x82]) + Data(repeating: 0x5e, count: 32)])
    #expect(await link.closed)

    let uncommitted = FakeBackend(process: FakeProcess(output: []))
    let (other, pending) = try await attached(direction: "reconcile", seed: 111, uncommitted)
    let otherLink = FakeLink(inbound: [], holdOpen: true)
    await other.relay(pending, link: otherLink)
    #expect(await uncommitted.started.isEmpty)
    #expect(await uncommitted.ran == recover)
    #expect(await otherLink.sent == [Data([0x83]) + Data("TRANSFER_UNCOMMITTED".utf8)])

    // The direction is bound by the proof: a to-guest proof is not a reconcile.
    let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
    let fresh = endpoint(FakeBackend(process: nil), authenticator: authenticator)
    let signed = request(seed: 112, authenticator: authenticator)
    let replayed = WorkerTransferAttachRequest(
        runId: runID, transferId: transferID, direction: "reconcile", guestPath: signed.guestPath,
        replacement: signed.replacement, maxEntries: signed.maxEntries,
        maxTotalBytes: signed.maxTotalBytes, maxEntryBytes: signed.maxEntryBytes,
        nonce: signed.nonce, proof: signed.proof)
    await #expect(throws: WorkerError.authenticationFailed) {
        _ = try await fresh.attach(try encode(replayed))
    }
}

@Test func reconcileWaitsForTheTransfersRelayToEnd() async throws {
    let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
    let worker = endpoint(FakeBackend(process: nil), authenticator: authenticator)
    _ = try await worker.attach(try encode(request(seed: 120, authenticator: authenticator)))
    await #expect(throws: WorkerError.invalidPhase("transfer busy")) {
        _ = try await worker.attach(try encode(request(
            direction: "reconcile", seed: 121, authenticator: authenticator)))
    }
    await worker.release(transferID)
    _ = try await worker.attach(try encode(request(
        direction: "reconcile", seed: 122, authenticator: authenticator)))
}

private func attached(direction: String = "to-guest", seed: Int,
                      _ backend: FakeBackend) async throws
    -> (WorkerTransferEndpoint, WorkerTransferAttachRequest) {
    let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
    let worker = endpoint(backend, authenticator: authenticator)
    let (accepted, _) = try await worker.attach(try encode(request(
        direction: direction, seed: seed, authenticator: authenticator)))
    return (worker, accepted)
}

@Test func relayForwardsBothWaysAndEndsOnTheTerminalFrame() async throws {
    let ack = prefixed([0x81] + [UInt8](repeating: 0, count: 16))
    let done = prefixed([0x82] + [UInt8](repeating: 9, count: 32))
    let process = FakeProcess(output: [ack, done])
    let backend = FakeBackend(process: process)
    let (worker, accepted) = try await attached(seed: 50, backend)
    let link = FakeLink(inbound: [Data([4])])
    await worker.relay(accepted, link: link)
    #expect(await backend.started == [["receive", "/work/in", "fail-if-exists", transferID,
                                       "10", "100", "100", "/var/lib/koala/transfers"]])
    #expect(await link.sent == [Data(ack.dropFirst(4)), Data(done.dropFirst(4))])
    #expect(await link.closed)
    #expect(await backend.ran.isEmpty, "an acknowledged commit needs no recovery")
}

@Test func relayRefusesHostFramesNotAllowedForTheDirection() async throws {
    let process = FakeProcess(output: [], finish: false)
    let backend = FakeBackend(process: process)
    let (worker, accepted) = try await attached(seed: 60, backend)
    await worker.relay(accepted, link: FakeLink(inbound: [Data([0x81]) + Data(count: 16)]))
    #expect(await process.killed)
    #expect(await process.written.isEmpty)
    #expect(await backend.ran == [["recover", "/work/in", transferID, "/var/lib/koala/transfers"]])
}

@Test func lostAgentWithACommitRecordIsReportedCommitted() async throws {
    let digest = String(repeating: "cd", count: 32)
    let process = FakeProcess(output: [])
    let backend = FakeBackend(process: process,
                              record: Data("v1 committed sha256:\(digest)\n".utf8))
    let (worker, accepted) = try await attached(seed: 70, backend)
    let link = FakeLink(inbound: [], holdOpen: true)
    await worker.relay(accepted, link: link)
    #expect(await link.sent == [Data([0x82]) + Data(repeating: 0xcd, count: 32)])
    #expect(await backend.ran == [["recover", "/work/in", transferID, "/var/lib/koala/transfers"]],
            "recover settles the commit and removes the replaced tree at the staging name")
}

@Test func lostAgentWithoutARecordIsAbortedAndReported() async throws {
    let backend = FakeBackend(process: FakeProcess(output: [prefixed([0x81] + [UInt8](repeating: 0, count: 16))]))
    let (worker, accepted) = try await attached(seed: 80, backend)
    let link = FakeLink(inbound: [], holdOpen: true)
    await worker.relay(accepted, link: link)
    #expect(await backend.ran == [["recover", "/work/in", transferID, "/var/lib/koala/transfers"]])
    #expect(await link.sent.last == Data([0x83]) + Data("TRANSFER_AGENT_LOST".utf8))
}

@Test func malformedAgentOutputKillsAbortsAndReports() async throws {
    let process = FakeProcess(output: [Data([0, 0, 0, 0])], finish: false)
    let backend = FakeBackend(process: process,
                              record: Data("v1 committed sha256:\(String(repeating: "ab", count: 32))\n".utf8))
    let (worker, accepted) = try await attached(seed: 90, backend)
    let link = FakeLink(inbound: [], holdOpen: true)
    await worker.relay(accepted, link: link)
    #expect(await process.killed)
    #expect(await backend.ran == [["recover", "/work/in", transferID, "/var/lib/koala/transfers"]])
    #expect(await link.sent == [Data([0x83]) + Data("TRANSFER_AGENT_PROTOCOL".utf8)])
}

@Test func managerDisconnectClosesReceiveInputAndKillsSend() async throws {
    let lostError = prefixed([0x83] + Array("TRANSFER_CHANNEL_LOST".utf8))
    let receiving = FakeProcess(output: [], finish: false, exitOnInputClose: lostError)
    let receiveBackend = FakeBackend(process: receiving)
    let (receiveWorker, receiveRequest) = try await attached(seed: 100, receiveBackend)
    await receiveWorker.relay(receiveRequest, link: FakeLink(inbound: [], holdOpen: false))
    #expect(await receiving.inputClosed)
    #expect(await receiveBackend.ran.isEmpty, "the agent reported and cleaned its own staging")

    let sending = FakeProcess(output: [], finish: false)
    let sendBackend = FakeBackend(process: sending)
    let (sendWorker, sendRequest) = try await attached(direction: "from-guest", seed: 101, sendBackend)
    let link = FakeLink(inbound: [], holdOpen: false)
    await sendWorker.relay(sendRequest, link: link)
    #expect(await sending.killed)
    #expect(await sendBackend.started.first?.first == "send")
    #expect(await sendBackend.ran.isEmpty, "a sending agent has no staging")
    #expect(await link.sent.last == Data([0x83]) + Data("TRANSFER_AGENT_LOST".utf8))
}

@Test func agentStartFailureReportsWithoutAGuestProcess() async throws {
    let backend = FakeBackend(process: nil)
    let (worker, accepted) = try await attached(seed: 110, backend)
    let link = FakeLink(inbound: [])
    await worker.relay(accepted, link: link)
    #expect(await link.sent == [Data([0x83]) + Data("TRANSFER_AGENT_LOST".utf8)])
    #expect(await link.closed)
}
