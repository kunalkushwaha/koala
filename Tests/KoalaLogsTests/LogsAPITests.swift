import Crypto
import Foundation
import KoalaAPI
import Testing
@_spi(Testing) @testable import KoalaCore
@testable import KoalaLogs

// W08B1: the logs API over a real store and spool.

private let execution = "0b3f9d1e-0000-4000-8000-0000000000e1"

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private struct World {
    let root: URL
    let store: StateStore
    let spool: LogSpool
    let service: LogsService
    let clock: Clock

    init(perRun: Int64 = 16 << 20) async throws {
        root = URL(fileURLWithPath: "/tmp/kla-\(UUID().uuidString.prefix(8).lowercased())")
        store = try StateStore(root: root.appendingPathComponent("state"))
        let clock = Clock()
        self.clock = clock
        spool = try await LogSpool.open(
            directory: root.appendingPathComponent("logs"), index: store,
            policy: try LogSpoolPolicy(perRunBytes: perRun, totalBytes: 64 << 20,
                                       segmentBytes: 65_554, ingressBytes: 4 << 20,
                                       completedRetention: 60, auditRetention: 60, auditRateLimit: 60),
            now: { clock.now }).0
        service = LogsService(store: store, spool: spool, followersPerUID: 8,
                              poll: .milliseconds(10), heartbeat: .milliseconds(200))
        for (vm, run) in [("vm-a", "run-a"), ("vm-b", "run-b")] {
            _ = try await store.createVM(VMCreation(
                id: vm, name: vm, mode: .environment, cleanupPolicy: .retain,
                normalizedSpec: Data("{\"profile\":\"lean\"}".utf8), imageDigest: "sha256:image",
                runtimeDigest: "sha256:runtime", profileID: "lean-v1", operationID: "create-\(vm)",
                createdAt: "2027-01-01T00:00:00.000Z"))
            _ = try await store.completeCreation(vmID: vm, operationID: "create-\(vm)",
                                                 completedAt: "2027-01-01T00:00:01.000Z")
            _ = try await store.beginRun(RunCreation(
                id: run, vmID: vm, operationID: "start-\(run)", ownerInstanceID: "w-\(run)",
                createdAt: "2027-01-01T00:00:02.000Z", leases: [], reservations: []))
            _ = try await store.markRunReady(runID: run, ownerInstanceID: "w-\(run)",
                                             completedAt: "2027-01-01T00:00:03.000Z")
        }
        let canonical = Data("{\"argv\":[\"/bin/true\"]}".utf8)
        _ = try await store.beginExecution(ExecutionAcceptance(
            id: execution, vmID: "vm-a", runID: "run-a", operationID: "0b3f9d1e-0000-4000-8000-0000000000e2",
            kind: .exec, canonicalRequest: canonical,
            requestDigest: SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined(),
            createdAt: "2027-01-01T00:00:04.000Z", deadlineAt: nil, readyGuestChannel: true,
            idempotencyScope: nil, idempotencyKey: nil))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func stream(_ channel: LogChannel) async throws -> LogStreamRecord {
        try await spool.createStream(vmID: "vm-a", runID: "run-a",
                                     executionID: channel == .serial ? nil : execution, channel: channel)
    }

    func get(_ query: [String: String], vm: String = "vm-a", uid: UInt32 = UInt32(geteuid())) async
        -> (Int, [String: Any]) {
        let response = await service.handle(APIRequest(
            method: "GET", path: "/v1/vms/\(vm)/logs", query: query, pathParameters: ["id": vm], peerUID: uid))
        let object = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
        return (response.status, object)
    }
}

private func bytes(_ page: [String: Any], channel: String? = nil) -> Data {
    ((page["entries"] as? [[String: Any]]) ?? []).reduce(Data()) { data, entry in
        guard channel == nil || entry["channel"] as? String == channel,
              let encoded = entry["data"] as? String, let decoded = Data(base64Encoded: encoded) else { return data }
        return data + decoded
    }
}

private func code(_ object: [String: Any]) -> String? { (object["error"] as? [String: Any])?["code"] as? String }

@Test func pagesResumeByCursorUntilComplete() async throws {
    let w = try await World(); defer { w.remove() }
    let out = try await w.stream(.stdout)
    let err = try await w.stream(.stderr)
    var expected = Data()
    for index in 0..<40 {
        let chunk = Data("out \(index) \u{1b}[2J\u{07}\n".utf8)
        expected += chunk
        w.spool.offer(streamID: out.id, bytes: chunk)
        w.spool.offer(streamID: err.id, bytes: Data("err \(index)\n".utf8))
    }
    await w.spool.flush()
    var collected = Data()
    var query = ["runId": "run-a", "executionId": execution, "limitBytes": "200"]
    var pages = 0
    while true {
        let (status, page) = await w.get(query)
        #expect(status == 200)
        collected += bytes(page, channel: "stdout")
        pages += 1
        // The JSON carries guest bytes only as base64.
        let raw = try JSONSerialization.data(withJSONObject: page)
        #expect(!raw.contains(0x1b) && !raw.contains(0x07))
        guard let cursor = page["cursor"] as? String, bytes(page).count > 0 else { break }
        query["cursor"] = cursor
        if pages > 100 { break }
    }
    #expect(collected == expected && pages > 3)
    // Terminal streams read to their end are complete.
    try await w.spool.markTerminal(streamID: out.id)
    try await w.spool.markTerminal(streamID: err.id)
    let (_, last) = await w.get(query)
    #expect(last["complete"] as? Bool == true)
}

@Test func cursorsAreBoundAndTamperEvident() async throws {
    let w = try await World(); defer { w.remove() }
    let out = try await w.stream(.stdout)
    w.spool.offer(streamID: out.id, bytes: Data("hello".utf8)); await w.spool.flush()
    let (_, page) = await w.get(["runId": "run-a", "executionId": execution])
    let cursor = try #require(page["cursor"] as? String)
    var tampered = Array(cursor); tampered[5] = tampered[5] == "A" ? "B" : "A"
    let other = LogsService(store: w.store, spool: w.spool)
    for (query, uid) in [
        (["runId": "run-a", "executionId": execution, "cursor": String(tampered)], UInt32(geteuid())),
        (["runId": "run-a", "executionId": execution, "cursor": cursor], UInt32(4242)),
        (["runId": "run-a", "source": "serial", "cursor": cursor], UInt32(geteuid())),
    ] {
        let (status, object) = await w.get(query, uid: uid)
        #expect(status == 400 && code(object) == "INVALID_CURSOR", "\(query) \(uid)")
    }
    let foreign = await other.handle(APIRequest(
        method: "GET", path: "/v1/vms/vm-a/logs",
        query: ["runId": "run-a", "executionId": execution, "cursor": cursor], pathParameters: ["id": "vm-a"]))
    #expect(foreign.status == 400, "a cursor from another manager process is refused")
}

@Test func requestErrorsAreTyped() async throws {
    let w = try await World(); defer { w.remove() }
    let cases: [([String: String], String, Int, String)] = [
        (["executionId": execution], "vm-a", 400, "INVALID_ARGUMENT"),
        (["runId": "run-a", "executionId": execution, "source": "serial"], "vm-a", 400, "INVALID_ARGUMENT"),
        (["runId": "run-a", "executionId": execution, "limitBytes": "0"], "vm-a", 400, "INVALID_ARGUMENT"),
        (["runId": "run-a", "executionId": execution, "channels": "serial"], "vm-a", 400, "INVALID_ARGUMENT"),
        (["runId": "run-a", "executionId": execution, "surprise": "1"], "vm-a", 400, "INVALID_ARGUMENT"),
        (["runId": "run-a", "executionId": execution], "vm-missing", 404, "NOT_FOUND"),
        (["runId": "run-b", "executionId": execution], "vm-a", 409, "STALE_RUN"),
        (["runId": "run-b", "executionId": execution], "vm-b", 404, "NOT_FOUND"),
    ]
    for (query, vm, status, expected) in cases {
        let (actual, object) = await w.get(query, vm: vm)
        #expect(actual == status && code(object) == expected, "\(query) \(vm)")
    }
    // An execution with no output yet is an empty page, not an error.
    let (status, page) = await w.get(["runId": "run-a", "executionId": execution])
    #expect(status == 200 && (page["entries"] as? [Any])?.isEmpty == true && page["complete"] as? Bool == false)
}

@Test func evictionIsAGapAndExpiryIsGone() async throws {
    let w = try await World(perRun: 2 * 65_554); defer { w.remove() }
    // vm-b has no pending operation, so its stream becomes prunable.
    let serial = try await w.spool.createStream(vmID: "vm-b", runID: "run-b", executionID: nil, channel: .serial)
    let (_, first) = await w.get(["runId": "run-b", "source": "serial"], vm: "vm-b")
    let start = try #require(first["cursor"] as? String)
    for index in 0..<10 {
        w.spool.offer(streamID: serial.id, bytes: Data(repeating: UInt8(index), count: 30_000))
        await w.spool.flush()
    }
    let (_, page) = await w.get(["runId": "run-b", "source": "serial", "cursor": start], vm: "vm-b")
    let leading = try #require((page["entries"] as? [[String: Any]])?.first?["gap"] as? [String: Any])
    #expect(leading["reason"] as? String == "evicted" && leading["first"] as? Int == 1)
    #expect(page["truncated"] as? Bool == true)

    // After the run ends and retention passes, the stream is gone: 410.
    try await w.store.confirmTermination(runID: "run-b", at: "2027-01-01T00:05:00.000Z",
                                         evidence: Data("{\"source\":\"test\"}".utf8), operationID: "start-run-b")
    _ = try await w.spool.prune()
    w.clock.advance(120)
    #expect(try await w.spool.prune().streams == 1)
    for query in [["runId": "run-b", "source": "serial", "cursor": start], ["runId": "run-b", "source": "serial"]] {
        let (status, object) = await w.get(query, vm: "vm-b")
        #expect(status == 410 && code(object) == "RETENTION_EXPIRED", "\(query)")
    }
}

@Test func followDeliversRacingAppendsExactlyOnceThenEnds() async throws {
    let w = try await World(); defer { w.remove() }
    let out = try await w.stream(.stdout)
    var expected = Data()
    for index in 0..<20 { let chunk = Data("pre \(index)\n".utf8); expected += chunk; w.spool.offer(streamID: out.id, bytes: chunk) }
    await w.spool.flush()
    let response = await w.service.handle(APIRequest(
        method: "GET", path: "/v1/vms/vm-a/logs",
        query: ["runId": "run-a", "executionId": execution, "follow": "true"], pathParameters: ["id": "vm-a"]))
    let stream = try #require(response.stream)
    #expect(response.status == 200 && response.headers["Content-Type"] == "application/x-ndjson")
    var appended = Data()
    let writer = Task {
        for index in 0..<200 {
            let chunk = Data("live \(index)\n".utf8)
            appended += chunk
            w.spool.offer(streamID: out.id, bytes: chunk)
            if index % 7 == 0 { await w.spool.flush() }
        }
        await w.spool.flush()
        try await w.spool.markTerminal(streamID: out.id)
        for channel in [LogChannel.stderr] { try await w.spool.markTerminal(streamID: (try await w.stream(channel)).id) }
        return appended
    }
    var received = Data()
    var end: [String: Any]?
    var heartbeats = 0
    var lastCursor: String?
    while end == nil, let chunk = try await stream.next() {
        for line in chunk.split(separator: 0x0a) {
            let object = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            #expect(object["v"] as? Int == 1)
            if let cursor = object["cursor"] as? String { lastCursor = cursor }
            switch object["type"] as? String {
            case "end": end = object
            case "heartbeat": heartbeats += 1
            default:
                if let encoded = object["data"] as? String { received += Data(base64Encoded: encoded)! }
            }
        }
    }
    expected += try await writer.value
    #expect(received == expected, "every byte once, in order")
    #expect(end?["reason"] as? String == "complete" && lastCursor != nil)
    #expect(try await stream.next() == nil)
    _ = heartbeats
}

@Test func followersAreQuotaBoundedPerUser() async throws {
    let w = try await World(); defer { w.remove() }
    _ = try await w.stream(.stdout)
    var held: [any APIResponseStream] = []
    let query = ["runId": "run-a", "executionId": execution, "follow": "true"]
    for _ in 0..<8 {
        let response = await w.service.handle(APIRequest(method: "GET", path: "/v1/vms/vm-a/logs", query: query,
                                                         pathParameters: ["id": "vm-a"], peerUID: 501))
        held.append(try #require(response.stream))
    }
    let refused = await w.service.handle(APIRequest(method: "GET", path: "/v1/vms/vm-a/logs", query: query,
                                                    pathParameters: ["id": "vm-a"], peerUID: 501))
    #expect(refused.status == 429)
    let otherUser = await w.service.handle(APIRequest(method: "GET", path: "/v1/vms/vm-a/logs", query: query,
                                                      pathParameters: ["id": "vm-a"], peerUID: 502))
    #expect(otherUser.status == 200, "quotas are per user")
    await held[0].cancel()
    await held[0].cancel()   // idempotent release
    let again = await w.service.handle(APIRequest(method: "GET", path: "/v1/vms/vm-a/logs", query: query,
                                                  pathParameters: ["id": "vm-a"], peerUID: 501))
    #expect(again.status == 200)
    #expect(w.service.quota.count(501) == 8)
}

/// C44 (#435): a query reads only its own execution's streams, or only the
/// run's serial stream, however many other executions the run has.
@Test func aQueryReadsOnlyItsOwnExecutionsStreams() async throws {
    let w = try await World(); defer { w.remove() }
    let other = "0b3f9d1e-0000-4000-8000-0000000000f1"
    let canonical = Data("{\"argv\":[\"/bin/true\"]}".utf8)
    _ = try await w.store.beginExecution(ExecutionAcceptance(
        id: other, vmID: "vm-a", runID: "run-a", operationID: "0b3f9d1e-0000-4000-8000-0000000000f2",
        kind: .exec, canonicalRequest: canonical,
        requestDigest: SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined(),
        createdAt: "2027-01-01T00:00:05.000Z", deadlineAt: nil, readyGuestChannel: true,
        idempotencyScope: nil, idempotencyKey: nil))
    let mine = try await w.stream(.stdout)
    let theirs = try await w.spool.createStream(vmID: "vm-a", runID: "run-a",
                                                executionID: other, channel: .stdout)
    let serial = try await w.stream(.serial)
    w.spool.offer(streamID: mine.id, bytes: Data("mine\n".utf8))
    w.spool.offer(streamID: theirs.id, bytes: Data("theirs\n".utf8))
    w.spool.offer(streamID: serial.id, bytes: Data("console\n".utf8))
    await w.spool.flush()
    let (_, a) = await w.get(["runId": "run-a", "executionId": execution])
    let (_, b) = await w.get(["runId": "run-a", "executionId": other])
    let (_, s) = await w.get(["runId": "run-a", "source": "serial"])
    #expect(bytes(a) == Data("mine\n".utf8))
    #expect(bytes(b) == Data("theirs\n".utf8))
    #expect(bytes(s) == Data("console\n".utf8))
    #expect(try await w.store.logStreams(runID: "run-a", executionID: execution).map(\.id) == [mine.id])
    #expect(try await w.store.logStreams(runID: "run-a", executionID: nil).map(\.id) == [serial.id])
    #expect(try await w.store.logStreams(runID: "run-b", executionID: execution).isEmpty)
}
