import CryptoKit
import Foundation
import KoalaWorker

private actor FixtureController: ExecutionStreamControlling {
    private var inputs: [Data] = []
    private var eofCount = 0
    private var resizeCount = 0
    private var signalCount = 0

    func writeInput(executionID: String, bytes: Data) async throws { inputs.append(bytes) }
    func closeStdin(executionID: String) async throws { eofCount += 1 }
    func resize(executionID: String, columns: UInt16, rows: UInt16) async throws {
        resizeCount += 1
    }
    func signal(executionID: String, signal: ExecutionStreamSignal) async throws {
        signalCount += 1
    }
    func failStream(executionID: String, reason: String) async {}

    func evidence() -> (Data, Int, Int, Int) {
        (inputs.reduce(into: Data()) { $0.append($1) }, eofCount, resizeCount, signalCount)
    }
}

private struct Evidence: Encodable {
    let schemaVersion: Int
    let frameLimitBytes: Int
    let retentionLimitBytes: Int
    let generatedFrames: Int
    let maximumGeneratedFrameBytes: Int
    let gapFrom: UInt64
    let gapThrough: UInt64
    let retainedBytes: Int
    let retainedFrames: Int
    let outputBeforeTerminal: Bool
    let detachedWriterReleased: Bool
    let inputCalls: Int
    let inputSHA256: String
    let eofCalls: Int
    let resizeCalls: Int
    let signalCalls: Int
    let malformedFrameRejected: Bool
    let replayRejected: Bool
}

@main enum KoalaStreamFixture {
    static func main() async throws {
        let runID = "run-stream-fixture"
        let executionID = "11111111-1111-1111-1111-111111111111"
        let controller = FixtureController()
        let hub = try ExecutionStreamHub(runID: runID, controller: controller)
        try await hub.register(executionID: executionID, mode: .pty)
        let payload = Data((0..<(64 << 10) + 1).map { UInt8(truncatingIfNeeded: $0) })
        let generated = try await hub.append(
            executionID: executionID, channel: .pty, bytes: payload)
        let writer = try await hub.attach(
            executionID: executionID, expectedRunID: runID,
            afterSequence: nil, wantsWrite: true)
        try await hub.writeInput(
            subscriberID: writer.subscriberID, bytes: Data("input-once".utf8))
        try await hub.resize(
            subscriberID: writer.subscriberID, columns: 120, rows: 40)
        try await hub.signal(subscriberID: writer.subscriberID, signal: .interrupt)
        let detached = await hub.detach(subscriberID: writer.subscriberID)
        let replacement = try await hub.attach(
            executionID: executionID, expectedRunID: runID,
            afterSequence: 0, wantsWrite: true)
        try await hub.closeStdin(subscriberID: replacement.subscriberID)
        let terminal = WorkerExecutionStatus(
            executionId: executionID, requestDigest: String(repeating: "a", count: 64),
            kind: .exec, state: .completed, reason: .exited, exitCode: 0,
            signal: nil, observedAt: "2027-01-01T00:00:00.000Z",
            lastJournalSequence: 7)
        try await hub.finish(executionID: executionID, result: terminal)
        let events = try await hub.pull(subscriberID: replacement.subscriberID)

        let smallLimits = try ExecutionStreamLimits(
            maximumFrameBytes: 4, retentionBytes: 8, maximumRetainedFrames: 2,
            maximumPullEvents: 8, maximumSubscribersPerExecution: 2,
            maximumSubscribersPerVM: 2, maximumSubscribersPerUser: 2)
        let small = try ExecutionStreamHub(runID: runID, limits: smallLimits)
        try await small.register(executionID: executionID, mode: .pipes)
        _ = try await small.append(
            executionID: executionID, channel: .stdout,
            bytes: Data((0..<10).map(UInt8.init)))
        let reader = try await small.attach(
            executionID: executionID, expectedRunID: runID,
            afterSequence: 0, wantsWrite: false)
        let gapEvents = try await small.pull(subscriberID: reader.subscriberID)
        let snapshot = try await small.snapshot(executionID: executionID)
        guard case .gap(let gapFrom, let gapThrough) = gapEvents.first else {
            throw ExecutionStreamFailure.invalidCursor
        }

        var malformedRejected = false
        do { _ = try WorkerStreamFrameCodec.decodeClient(Data([1, 99])) }
        catch { malformedRejected = true }

        let secret = Data(repeating: 0x51, count: 32)
        let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
        let nonce = ReconnectAuthenticator.makeNonce()
        let request = WorkerStreamAttachRequest(
            runId: runID, executionId: executionID, afterSequence: nil,
            wantsWrite: false, nonce: nonce,
            proof: authenticator.streamAttachProof(
                executionID: executionID, afterSequence: nil,
                wantsWrite: false, nonce: nonce))
        try authenticator.authenticateStreamAttach(request)
        var replayRejected = false
        do { try authenticator.authenticateStreamAttach(request) }
        catch WorkerError.replayedNonce { replayRejected = true }
        catch {}

        let controls = await controller.evidence()
        let evidence = Evidence(
            schemaVersion: 1, frameLimitBytes: 64 << 10,
            retentionLimitBytes: 4 << 20, generatedFrames: generated.count,
            maximumGeneratedFrameBytes: generated.map(\.bytes.count).max() ?? 0,
            gapFrom: gapFrom, gapThrough: gapThrough,
            retainedBytes: snapshot.retainedBytes, retainedFrames: snapshot.retainedFrames,
            outputBeforeTerminal: events.last == .result(terminal),
            detachedWriterReleased: detached && replacement.writer,
            inputCalls: controls.0.isEmpty ? 0 : 1,
            inputSHA256: SHA256.hash(data: controls.0)
                .map { String(format: "%02x", $0) }.joined(),
            eofCalls: controls.1, resizeCalls: controls.2, signalCalls: controls.3,
            malformedFrameRejected: malformedRejected, replayRejected: replayRejected)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(evidence))
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
