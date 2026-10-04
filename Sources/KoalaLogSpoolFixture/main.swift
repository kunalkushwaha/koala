import CryptoKit
import Darwin
import Foundation
@_spi(Testing) import KoalaCore
import KoalaLogs

// W08A1 fixture: crash the spool at each fault point, recover it, and flood
// it, writing JSON evidence for `scripts/validate_w08a1.py`.
//
//   koala-log-spool-fixture prepare  DIR
//   koala-log-spool-fixture crash    DIR POINT     (exits 86 at POINT)
//   koala-log-spool-fixture recover  DIR OUT.json
//   koala-log-spool-fixture flood    DIR OUT.json HOST_CANARY

let segment = Int64(LogRecordCodec.headerBytes + LogRecordCodec.maximumPayloadBytes)
let policy = try! LogSpoolPolicy(
    perRunBytes: 4 * segment, totalBytes: 16 * segment, segmentBytes: segment,
    ingressBytes: 1 << 20, completedRetention: 86_400, auditRetention: 86_400, auditRateLimit: 60)

/// A self-describing payload: `W08A1:<counter>:` then bytes derived from
/// the counter, so the validator recomputes every retained record exactly.
func payload(_ counter: Int, size: Int = 30_000) -> Data {
    var data = Data("W08A1:\(String(format: "%08d", counter)):".utf8)
    var state = UInt32(truncatingIfNeeded: counter &* 2_654_435_761 &+ 1)
    while data.count < size {
        state = state &* 1_103_515_245 &+ 12_345
        data.append(UInt8(truncatingIfNeeded: state >> 16))
    }
    return data
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("koala-log-spool-fixture: \(message)\n".utf8))
    exit(2)
}

struct Paths {
    let root: URL
    var state: URL { root.appendingPathComponent("state") }
    var logs: URL { root.appendingPathComponent("logs") }
    var counter: URL { root.appendingPathComponent("counter") }
}

func store(_ paths: Paths) throws -> StateStore { try StateStore(root: paths.state) }

func ensureRun(_ store: StateStore, vm: String, run: String) async throws {
    if (try? await store.run(id: run)) != nil { return }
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
}

/// The counter of the next payload, persisted so offers stay unique across
/// processes (a crashed offer's counter is never reused).
func nextCounters(_ paths: Paths, count: Int) -> Range<Int> {
    let current = (try? String(contentsOf: paths.counter, encoding: .utf8)).flatMap { Int($0) } ?? 0
    try! String(current + count).write(to: paths.counter, atomically: true, encoding: .utf8)
    return current..<(current + count)
}

func offer(_ spool: LogSpool, _ paths: Paths, stream: String, count: Int) async {
    for counter in nextCounters(paths, count: count) {
        spool.offer(streamID: stream, bytes: payload(counter))
    }
    await spool.flush()
}

func streamNamed(_ store: StateStore, _ spool: LogSpool, run: String, channel: LogChannel)
    async throws -> String {
    if let existing = try await store.logStreams(runID: run).first(where: { $0.channel == channel }) {
        return existing.id
    }
    return try await spool.createStream(vmID: "vm-\(run)", runID: run, executionID: nil,
                                        channel: channel).id
}

func summary(_ store: StateStore, _ spool: LogSpool) async throws -> [[String: Any]] {
    var result: [[String: Any]] = []
    for stream in try await store.logStreams(runID: nil) {
        let read = try await spool.read(streamID: stream.id, from: 1, maxBytes: Int.max)
        result.append([
            "id": stream.id, "nextSequence": stream.nextSequence,
            "entries": read.entries.map { entry -> [String: Any] in
                switch entry {
                case .record(let sequence, let channel, let bytes):
                    return ["record": sequence, "channel": channel.rawValue,
                            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()]
                case .gap(let first, let last, let reason, let bytes):
                    return ["gap": [first, last], "reason": reason.rawValue, "bytes": bytes]
                }
            },
        ])
    }
    return result
}

func write(_ object: Any, to path: String) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
    try! data.write(to: URL(fileURLWithPath: path))
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else { fail("usage") }
let paths = Paths(root: URL(fileURLWithPath: arguments[1], isDirectory: true))

switch arguments[0] {
case "prepare":
    let state = try store(paths)
    try await ensureRun(state, vm: "vm-run-a", run: "run-a")
    let (spool, _) = try await LogSpool.open(directory: paths.logs, index: state, policy: policy)
    let stream = try await streamNamed(state, spool, run: "run-a", channel: .stdout)
    await offer(spool, paths, stream: stream, count: 6)   // three segments

case "crash":
    guard arguments.count == 3, let point = LogFaultPoint(rawValue: arguments[2]) else { fail("point") }
    let state = try store(paths)
    try await ensureRun(state, vm: "vm-run-b", run: "run-b")
    let (spool, _) = try await LogSpool.open(
        directory: paths.logs, index: state, policy: policy,
        testing: LogSpoolTesting(faultPoint: point))
    switch point {
    case .afterSegmentReserve, .afterSegmentCreate:
        // The first segment of a new stream.
        let stream = try await streamNamed(state, spool, run: "run-b", channel: .stderr)
        await offer(spool, paths, stream: stream, count: 1)
    default:
        // Appends to the prepared stream rotate it and, past four
        // segments, evict its oldest.
        let stream = try await streamNamed(state, spool, run: "run-a", channel: .stdout)
        await offer(spool, paths, stream: stream, count: 8)
    }
    fail("fault point \(point.rawValue) was not reached")

case "recover":
    guard arguments.count == 3 else { fail("usage") }
    let state = try store(paths)
    let (spool, report) = try await LogSpool.open(directory: paths.logs, index: state, policy: policy)
    let before = try await summary(state, spool)
    // The recovered spool keeps working.
    let stream = try await streamNamed(state, spool, run: "run-a", channel: .stdout)
    await offer(spool, paths, stream: stream, count: 2)
    write([
        "report": [
            "cleanupIntentsCompleted": report.cleanupIntentsCompleted,
            "orphanFilesRemoved": report.orphanFilesRemoved,
            "uncommittedTailsTruncated": report.uncommittedTailsTruncated,
            "missingSegments": report.missingSegments, "corruptSegments": report.corruptSegments,
        ],
        "recovered": before, "afterAppend": try await summary(state, spool),
    ], to: arguments[2])

case "flood":
    guard arguments.count == 4 else { fail("usage") }
    let canary = arguments[3]
    let state = try store(paths)
    let floodPolicy = try LogSpoolPolicy(
        perRunBytes: 4 * segment, totalBytes: 16 * segment, segmentBytes: segment,
        ingressBytes: 256 << 10, completedRetention: 86_400, auditRetention: 86_400,
        auditRateLimit: 60)
    let (spool, _) = try await LogSpool.open(directory: paths.logs, index: state, policy: floodPolicy)
    var streams: [String] = []
    for index in 0..<8 {
        try await ensureRun(state, vm: "vm-flood-\(index)", run: "flood-\(index)")
        for channel in [LogChannel.stdout, .stderr, .serial] {
            streams.append(try await streamNamed(state, spool, run: "flood-\(index)", channel: channel))
        }
    }
    let fds = { () -> Int in (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
    let fdsBefore = fds()
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    final class Stats: @unchecked Sendable {
        let lock = NSLock()
        var offers = 0, accepted = 0, offeredBytes = 0
        var offerLatencies: [Double] = [], controlLatencies: [Double] = []
        var maxTotal: Int64 = 0, maxRun: Int64 = 0, maxQueued = 0
    }
    let stats = Stats()
    let targets = streams
    // Producers: guest-supplied bytes with terminal controls and a guest canary.
    let producers = (0..<4).map { worker in
        Task.detached {
            var counter = 0
            while clock.now < deadline {
                let stream = targets[(worker * 7 + counter) % targets.count]
                var bytes = Data("GUEST-CANARY \u{1b}[2J\u{07} \(worker):\(counter) ".utf8)
                bytes.append(Data(repeating: UInt8(counter % 251), count: 8_000))
                let started = clock.now
                let ok = spool.offer(streamID: stream, bytes: bytes)
                let elapsed = (clock.now - started) / .microseconds(1)
                stats.lock.withLock {
                    stats.offers += 1; stats.offeredBytes += bytes.count
                    if ok { stats.accepted += 1 }
                    stats.offerLatencies.append(elapsed)
                }
                counter += 1
                if counter % 64 == 0 { try? await Task.sleep(for: .microseconds(200)) }
            }
        }
    }
    // The writer: alternating stalls and a disk-full window.
    let writer = Task.detached {
        var round = 0
        while clock.now < deadline {
            let mode = round % 10
            await spool.setTesting(LogSpoolTesting(
                writeErrno: mode == 4 ? ENOSPC : nil,
                flushStall: mode == 7 ? .milliseconds(300) : nil))
            await spool.flush()
            let total = (try? await state.totalLogBytes()) ?? -1
            var worst: Int64 = 0
            for index in 0..<8 { worst = max(worst, (try? await state.runLogBytes(runID: "flood-\(index)")) ?? -1) }
            stats.lock.withLock {
                stats.maxTotal = max(stats.maxTotal, total); stats.maxRun = max(stats.maxRun, worst)
                stats.maxQueued = max(stats.maxQueued, spool.ingress.highWaterBytes)
            }
            round += 1
        }
        await spool.setTesting(LogSpoolTesting())
        await spool.flush()
    }
    // Control: an unrelated store read keeps answering during the flood.
    let control = Task.detached {
        while clock.now < deadline {
            let started = clock.now
            _ = try? await state.operation(id: "start-flood-7")
            let elapsed = (clock.now - started) / .microseconds(1)
            stats.lock.withLock { stats.controlLatencies.append(elapsed) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    // Two runs finish mid-flood, so the total bound has eligible data.
    let finisher = Task.detached {
        try? await Task.sleep(for: .milliseconds(1_500))
        for index in 0..<2 {
            try? await state.confirmTermination(
                runID: "flood-\(index)", at: "2027-01-01T00:01:00.000Z",
                evidence: Data("{\"source\":\"fixture\"}".utf8), operationID: "start-flood-\(index)")
            for stream in (try? await state.logStreams(runID: "flood-\(index)")) ?? [] {
                try? await spool.markTerminal(streamID: stream.id)
            }
        }
    }
    for producer in producers { await producer.value }
    await finisher.value
    await writer.value; await control.value
    // A hostile audit attempt carrying the host canary is refused.
    var refused = 0
    for attempt in ["transition", "errorCode", "vmId"] {
        do {
            switch attempt {
            case "transition": _ = try AuditEventInput(kind: .operationFailed, transition: canary)
            case "errorCode": _ = try AuditEventInput(kind: .operationFailed, errorCode: canary)
            default: _ = try AuditEventInput(kind: .operationFailed, vmID: canary)
            }
        } catch { refused += 1 }
    }
    let sorted = { (values: [Double]) in values.sorted() }
    let offers = sorted(stats.offerLatencies), controls = sorted(stats.controlLatencies)
    let percentile = { (values: [Double], p: Double) in values.isEmpty ? 0 : values[min(values.count - 1, Int(Double(values.count) * p))] }
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    write([
        "offers": stats.offers, "accepted": stats.accepted, "offeredBytes": stats.offeredBytes,
        "offerMicros": ["p50": percentile(offers, 0.5), "p99": percentile(offers, 0.99), "max": offers.last ?? 0],
        "controlMicros": ["p50": percentile(controls, 0.5), "p99": percentile(controls, 0.99),
                          "max": controls.last ?? 0, "samples": controls.count],
        "maxTotalBytes": stats.maxTotal, "maxRunBytes": stats.maxRun,
        "ingressHighWater": stats.maxQueued, "ingressCapacity": floodPolicy.ingressBytes,
        "totalBound": floodPolicy.totalBytes, "perRunBound": floodPolicy.perRunBytes,
        "fdsBefore": fdsBefore, "fdsAfter": fds(), "maxRSSBytes": usage.ru_maxrss,
        "canaryAuditRefusals": refused,
        "streams": try await summary(state, spool),
    ], to: arguments[2])

// W08A2: producers and the projector across a crash.
case "producer-prepare":
    let state = try store(paths)
    try await ensureRun(state, vm: "vm-serial", run: "run-serial")
    _ = try await state.markRunReady(runID: "run-serial", ownerInstanceID: "w-run-serial",
                                     completedAt: "2027-01-01T00:00:03.000Z")
    var serial = Data()
    for counter in 0..<20 { serial += payload(1_000 + counter) }   // 600,000 bytes
    try serial.write(to: paths.root.appendingPathComponent("serial.log"))
    for index in 0..<7 {
        let id = String(format: "00000000-0000-4000-8000-%012d", index)
        _ = try await state.acceptOperation(OperationAcceptance(
            id: id, kind: "image.pull", createdAt: "2027-01-01T00:00:0\(index).000Z"))
        try await state.advanceOperation(id: id, state: .failed, checkpoint: "failed",
                                         errorCode: "IMAGE_NOT_FOUND",
                                         completedAt: "2027-01-01T00:01:0\(index).000Z")
    }

case "producer-crash", "producer-recover":
    let crashing = arguments[0] == "producer-crash"
    guard arguments.count == 3 else { fail("usage") }
    let state = try store(paths)
    var testing = LogSpoolTesting()
    if crashing {
        guard let point = LogFaultPoint(rawValue: arguments[2]) else { fail("point") }
        testing.faultPoint = point
    }
    // Large enough that nothing is evicted: the stream must equal the file.
    let roomy = try LogSpoolPolicy(
        perRunBytes: 16 * segment, totalBytes: 32 * segment, segmentBytes: segment,
        ingressBytes: 1 << 20, completedRetention: 86_400, auditRetention: 86_400, auditRateLimit: 60)
    let (spool, _) = try await LogSpool.open(directory: paths.logs, index: state, policy: roomy,
                                             testing: testing)
    let serialURL = paths.root.appendingPathComponent("serial.log")
    let ingestor = SerialLogIngestor(store: state, spool: spool, maximumBytesPerTick: 70_000) { _ in serialURL }
    let projector = AuditProjector(store: state)
    var rounds = 0
    while true {
        let projected = try await projector.tick(limit: 2)
        let offered = try await ingestor.tick()
        await spool.flush()
        rounds += 1
        if projected == 0 && offered == 0 { break }
        if rounds > 1_000 { fail("did not converge") }
    }
    if crashing { fail("fault point was not reached") }
    let streams = try await state.logStreams(runID: "run-serial")
    var bytes = Data()
    var gaps: [String] = []
    for stream in streams {
        for entry in try await spool.read(streamID: stream.id, from: 1, maxBytes: Int.max).entries {
            switch entry {
            case .record(_, _, let data): bytes += data
            case .gap(_, _, let reason, _): gaps.append(reason.rawValue)
            }
        }
    }
    let audit = try await state.auditEvents(after: 0, limit: 1_000).events
    write([
        "streams": streams.count, "gaps": gaps,
        "serialSHA256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
        "serialBytes": bytes.count,
        "fileSHA256": SHA256.hash(data: try Data(contentsOf: serialURL)).map { String(format: "%02x", $0) }.joined(),
        "auditOperationIDs": audit.compactMap { $0.event.kind == .operationFailed ? $0.event.operationID : nil },
        "auditKinds": audit.map(\.event.kind.rawValue),
    ], to: arguments[2])

default:
    fail("unknown mode \(arguments[0])")
}
