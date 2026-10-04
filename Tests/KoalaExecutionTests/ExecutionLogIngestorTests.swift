import CryptoKit
import Foundation
import KoalaAPI
import KoalaManager
import Testing
@_spi(Testing) @testable import KoalaCore
@testable import KoalaExecution
@testable import KoalaLogs

// W08A2: the execution output producer against scripted worker streams.

private enum Script: Sendable {
    case output(UInt8, UInt64, String)
    case gap(UInt64, UInt64)
    case result
    case raw(LocalWebSocketOutbound)
}

/// A worker stream serving `frames` after the requested cursor, a few per poll.
private final class FakeSession: LocalWebSocketSession, @unchecked Sendable {
    let maximumBinaryFrameBytes = 1 << 16
    let pausesReadingWhenBusy = false
    private let lock = NSLock()
    private var queue: [LocalWebSocketOutbound]
    private let mode: String
    private let perPoll: Int
    private(set) var detached = false

    init(mode: String, frames: [Script], after: UInt64?, perPoll: Int) {
        self.mode = mode; self.perPoll = perPoll
        queue = frames.compactMap { script in
            switch script {
            case .output(let channel, let sequence, let text):
                guard sequence > (after ?? 0) else { return nil }
                return .binary(Data([channel]) + Data((0..<8).map { UInt8(truncatingIfNeeded: sequence >> UInt64((7 - $0) * 8)) })
                               + Data(text.utf8))
            case .gap(let from, let through):
                guard through > (after ?? 0) else { return nil }
                return .text(Data("{\"type\":\"gap\",\"from\":\(from),\"through\":\(through)}".utf8))
            case .result:
                return .text(Data("{\"type\":\"execution_result\",\"result\":{}}".utf8))
            case .raw(let frame):
                return frame
            }
        }
    }

    func attached() async throws -> LocalWebSocketOutbound {
        .text(Data("{\"type\":\"attached\",\"mode\":\"\(mode)\",\"write\":false}".utf8))
    }
    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] { [] }
    func poll() async throws -> [LocalWebSocketOutbound] {
        lock.withLock {
            let next = Array(queue.prefix(perPoll)); queue.removeFirst(next.count); return next
        }
    }
    func detach() async { lock.withLock { detached = true } }
}

private final class FakeOpener: ExecutionStreamOpening, @unchecked Sendable {
    private let lock = NSLock()
    let frames: [Script]
    let mode: String
    let perPoll: Int
    private(set) var requests: [UInt64?] = []
    private(set) var sessions: [FakeSession] = []
    init(mode: String = "pipes", frames: [Script], perPoll: Int = 2) {
        self.mode = mode; self.frames = frames; self.perPoll = perPoll
    }
    func open(vmID: String, runID: String, executionID: String,
              afterSequence: UInt64?) async throws -> any LocalWebSocketSession {
        let session = FakeSession(mode: mode, frames: frames, after: afterSequence, perPoll: perPoll)
        lock.withLock { requests.append(afterSequence); sessions.append(session) }
        return session
    }
}

private struct World {
    let root: URL
    let store: StateStore
    var logs: URL { root.appendingPathComponent("logs") }

    init() async throws {
        root = URL(fileURLWithPath: "/tmp/kei-\(UUID().uuidString.prefix(8).lowercased())")
        store = try StateStore(root: root.appendingPathComponent("state"))
        _ = try await store.createVM(VMCreation(
            id: "vm-a", name: "vm-a", mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8), imageDigest: "sha256:image",
            runtimeDigest: "sha256:runtime", profileID: "lean-v1", operationID: "create-vm-a",
            createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await store.completeCreation(vmID: "vm-a", operationID: "create-vm-a",
                                             completedAt: "2027-01-01T00:00:01.000Z")
        _ = try await store.beginRun(RunCreation(
            id: "run-a", vmID: "vm-a", operationID: "start-run-a", ownerInstanceID: "w",
            createdAt: "2027-01-01T00:00:02.000Z", leases: [], reservations: []))
        _ = try await store.markRunReady(runID: "run-a", ownerInstanceID: "w",
                                         completedAt: "2027-01-01T00:00:03.000Z")
        let canonical = Data("{\"argv\":[\"/bin/true\"]}".utf8)
        _ = try await store.beginExecution(ExecutionAcceptance(
            id: "0b3f9d1e-0000-4000-8000-000000000001", vmID: "vm-a", runID: "run-a", operationID: "0b3f9d1e-0000-4000-8000-000000000002", kind: .exec,
            canonicalRequest: canonical,
            requestDigest: SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined(),
            createdAt: "2027-01-01T00:00:04.000Z", deadlineAt: nil, readyGuestChannel: true,
            idempotencyScope: nil, idempotencyKey: nil))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    func spool() async throws -> LogSpool { try await LogSpool.open(directory: logs, index: store).0 }

    func text(_ spool: LogSpool, _ channel: LogChannel) async throws -> [String] {
        guard let stream = try await store.logStreams(runID: "run-a").first(where: { $0.channel == channel }) else {
            return []
        }
        return try await spool.read(streamID: stream.id, from: 1, maxBytes: 1 << 20).entries.map {
            switch $0 {
            case .record(_, _, let data): String(decoding: data, as: UTF8.self)
            case .gap(_, _, let reason, _): "<\(reason.rawValue)>"
            }
        }
    }
}

private let script: [Script] = [
    .output(1, 1, "a"), .output(1, 2, "b"), .output(2, 3, "c"), .gap(4, 5),
    .output(1, 6, "f"), .output(2, 7, "g"), .result,
]

@Test func outputReachesTheSpoolInOrderWithoutAnAPIClient() async throws {
    let w = try await World(); defer { w.remove() }
    let spool = try await w.spool()
    let opener = FakeOpener(frames: script, perPoll: 3)
    let ingestor = ExecutionLogIngestor(store: w.store, spool: spool, opener: opener,
                                        maximumPollsPerExecution: 10)
    let report = await ingestor.tick()
    #expect(report.executionsCompleted == 1 && report.failures == 0 && report.sourceGaps == 2)
    #expect(try await w.text(spool, .stdout) == ["ab", "<missing>", "f"])
    #expect(try await w.text(spool, .stderr) == ["c", "<missing>", "g"])
    for stream in try await w.store.logStreams(runID: "run-a") {
        #expect(stream.terminal && stream.sourceCursor >= 6)
    }
    let allDetached = opener.sessions.allSatisfy { $0.detached }
    #expect(allDetached)
    // Finished executions are not re-attached.
    _ = await ingestor.tick()
    #expect(opener.requests.count == 1)
}

@Test func aRestartResumesFromTheCommittedCursorWithoutDuplicates() async throws {
    let w = try await World(); defer { w.remove() }
    var spool = try await w.spool()
    let opener = FakeOpener(frames: script, perPoll: 2)
    // The first process offers two polls and flushes only the first.
    let first = ExecutionLogIngestor(store: w.store, spool: spool, opener: opener,
                                     maximumPollsPerExecution: 1)
    _ = await first.tick()
    await spool.flush()
    _ = await first.tick()
    // ...then dies with the second poll still queued in ingress.
    spool = try await w.spool()
    let second = ExecutionLogIngestor(store: w.store, spool: spool, opener: opener,
                                      maximumPollsPerExecution: 10)
    _ = await second.tick()
    #expect(opener.requests == [nil, 2, 2], "resumed from the committed cursor")
    #expect(try await w.text(spool, .stdout) == ["ab", "<missing>", "f"])
    #expect(try await w.text(spool, .stderr) == ["c", "<missing>", "g"])
}

@Test func hostileWorkerFramesFailClosed() async throws {
    func binary(_ channel: UInt8, _ sequence: [UInt8], _ text: String) -> LocalWebSocketOutbound {
        .binary(Data([channel] + sequence) + Data(text.utf8))
    }
    let one: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 1]
    let zero: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]
    let hostile: [LocalWebSocketOutbound] = [
        binary(9, one, "x"),                                    // unknown channel
        .binary(Data([1, 0, 0])),                               // short
        binary(1, zero, "x"),                                   // sequence 0
        binary(3, one, "x"),                                    // pty frame in pipes mode
        .text(Data("{\"type\":\"surprise\"}".utf8)),
        .text(Data("not json".utf8)),
    ]
    for frame in hostile {
        let w = try await World(); defer { w.remove() }
        let spool = try await w.spool()
        let opener = FakeOpener(frames: [.raw(frame), .output(1, 2, "late")])
        let ingestor = ExecutionLogIngestor(store: w.store, spool: spool, opener: opener)
        let report = await ingestor.tick()
        await spool.flush()
        #expect(report.failures == 1 && report.bytesOffered == 0, "\(frame)")
        #expect(try await w.text(spool, .stdout).isEmpty)
        let allDetached = opener.sessions.allSatisfy { $0.detached }
        #expect(allDetached)
    }
}

@Test func aStalledSpoolDoesNotStallIngestion() async throws {
    let w = try await World(); defer { w.remove() }
    let spool = try await w.spool()
    await spool.setTesting(LogSpoolTesting(flushStall: .seconds(2)))
    let flushing = Task { await spool.flush() }
    let frames = (1...200).map { Script.output(1, UInt64($0), String(repeating: "x", count: 1_000)) }
    let ingestor = ExecutionLogIngestor(store: w.store, spool: spool,
                                        opener: FakeOpener(frames: frames, perPoll: 50),
                                        maximumPollsPerExecution: 4)
    let started = ContinuousClock.now
    let report = await ingestor.tick()
    #expect(ContinuousClock.now - started < .milliseconds(500), "ingestion did not wait for the flush")
    #expect(report.framesOffered == 200)
    flushing.cancel()
}

@Test func coalescedOffersNeverExceedOneRecord() async throws {
    let w = try await World(); defer { w.remove() }
    let spool = try await w.spool()
    let frames = (1...5).map { Script.output(1, UInt64($0), String(repeating: "y", count: 40_000)) } + [.result]
    let ingestor = ExecutionLogIngestor(store: w.store, spool: spool,
                                        opener: FakeOpener(frames: frames, perPoll: 10))
    _ = await ingestor.tick()
    let stream = try #require(try await w.store.logStreams(runID: "run-a").first { $0.channel == .stdout })
    let sizes = try await spool.read(streamID: stream.id, from: 1, maxBytes: 1 << 30).entries.compactMap {
        if case .record(_, _, let data) = $0 { data.count } else { nil }
    }
    #expect(sizes == [40_000, 40_000, 40_000, 40_000, 40_000])
    #expect(try await w.store.logStream(id: stream.id).sourceCursor == 5)
}

private final class FakeDirect: WorkerStreamConnecting, @unchecked Sendable {
    let opener: FakeOpener
    private let lock = NSLock()
    private(set) var writes: [Bool] = []
    init(_ opener: FakeOpener) { self.opener = opener }
    func connect(_ handle: ManagedWorkerHandle, executionID: String, afterSequence: UInt64?,
                 wantsWrite: Bool) async throws -> any LocalWebSocketSession {
        lock.withLock { writes.append(wantsWrite) }
        return try await opener.open(vmID: "", runID: handle.runID, executionID: executionID,
                                     afterSequence: afterSequence)
    }
}

@Test func drainCollectsEverythingThroughTheStoppingWorkersHandle() async throws {
    let w = try await World(); defer { w.remove() }
    let spool = try await w.spool()
    let direct = FakeDirect(FakeOpener(frames: script, perPoll: 1))
    // The lifecycle-path opener must not be used inside the mutation.
    let refusing = FakeOpener(frames: [])
    let ingestor = ExecutionLogIngestor(store: w.store, spool: spool, opener: refusing, direct: direct,
                                        maximumPollsPerExecution: 2)
    let handle = ManagedWorkerHandle(
        runID: "run-a", workerInstanceID: "w", pid: 1, processStartIdentity: "1:1",
        controlSocket: w.root.appendingPathComponent("c.sock"),
        journal: w.root.appendingPathComponent("j"), reconnectSecret: Data(repeating: 1, count: 32))
    await ingestor.drain(vmID: "vm-a", runID: "run-a", handle: handle, deadline: .seconds(5))
    // One frame per poll: the coalescing differs, the bytes and gaps do not.
    let stdout = try await w.text(spool, .stdout)
    let stderr = try await w.text(spool, .stderr)
    #expect(stdout.joined() == "ab<missing>f" && stderr.joined() == "c<missing>g", "\(stdout) \(stderr)")
    #expect(refusing.requests.isEmpty && !direct.writes.isEmpty && direct.writes.allSatisfy { !$0 })
    for stream in try await w.store.logStreams(runID: "run-a") { #expect(stream.terminal) }
}
