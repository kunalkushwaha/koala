import Foundation
@_spi(Testing) import KoalaCore
import Testing
@testable import KoalaTransfer
@testable import KoalaTransferHost

private let createdAt = "2026-10-04T00:00:00.000Z"

/// A channel whose far side is the reference receiver: it acknowledges each
/// stored frame and answers the manifest with its own digest.
private actor ReceiverChannel: TransferChannel {
    var receiver: TransferReceiver
    var replies: [TransferFrame] = []
    var waiters: [CheckedContinuation<TransferFrame, Error>] = []
    var closed = false
    var received: [TransferFrame] = []
    /// When set, acknowledgements are withheld (a slow or disconnected side).
    var holdAcks = false

    init(limits: FileTransferLimits) {
        receiver = TransferReceiver(maxEntries: limits.maxEntries,
                                    maxTotalBytes: limits.maxTotalBytes,
                                    maxEntryBytes: limits.maxEntryBytes)
    }

    func setHold(_ value: Bool) { holdAcks = value; if !value { flushAck() } }

    func send(_ frame: TransferFrame) async throws {
        guard !closed else { throw FileTransferServiceError.channelLost }
        received.append(frame)
        if case .query = frame { reply(ack()); return }
        if case .error = frame { return }
        do { try receiver.accept(frame) } catch let error as TransferError {
            reply(.error(code: error.code)); return
        }
        if case .manifest(let digest, _, _) = frame {
            reply(ack()); reply(.manifestAck(digest: digest))
        } else if !holdAcks {
            reply(ack())
        }
    }

    private func ack() -> TransferFrame {
        .ack(bytes: receiver.transferOffset, entries: Int64(receiver.entries.count))
    }
    private func flushAck() { reply(ack()) }
    private func reply(_ frame: TransferFrame) {
        if waiters.isEmpty { replies.append(frame) } else { waiters.removeFirst().resume(returning: frame) }
    }

    func receive() async throws -> TransferFrame {
        if !replies.isEmpty { return replies.removeFirst() }
        if closed { throw FileTransferServiceError.channelLost }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func close() async {
        closed = true
        for waiter in waiters { waiter.resume(throwing: FileTransferServiceError.channelLost) }
        waiters = []
    }
}

/// A channel whose far side is a guest sending a prepared tree.
private actor SenderChannel: TransferChannel {
    var outgoing: [TransferFrame]
    var acknowledgements: [TransferFrame] = []
    init(frames: [TransferFrame]) { outgoing = frames }
    func send(_ frame: TransferFrame) async throws { acknowledgements.append(frame) }
    func receive() async throws -> TransferFrame {
        guard !outgoing.isEmpty else { throw FileTransferServiceError.channelLost }
        return outgoing.removeFirst()
    }
    func close() async {}
}

private final class Opener: TransferChannelOpening, @unchecked Sendable {
    let lock = NSLock()
    var channels: [String: any TransferChannel] = [:]
    var makeSender: [TransferFrame]?
    func open(_ transfer: FileTransferRecord) async throws -> any TransferChannel {
        lock.withLock {
            let channel: any TransferChannel = makeSender.map { SenderChannel(frames: $0) }
                ?? ReceiverChannel(limits: transfer.limits)
            channels[transfer.id] = channel
            return channel
        }
    }
    func channel(_ id: String) -> (any TransferChannel)? { lock.withLock { channels[id] } }

    enum Reconciliation { case busy, settled(String?), unreachable }
    var reconciliations: [String: [Reconciliation]] = [:]
    var reconciled: [String] = []
    func reconcile(_ transfer: FileTransferRecord) async throws -> String? {
        let next = lock.withLock { () -> Reconciliation in
            reconciled.append(transfer.id)
            guard var queue = reconciliations[transfer.id], !queue.isEmpty else { return .unreachable }
            let value = queue.removeFirst(); reconciliations[transfer.id] = queue
            return value
        }
        switch next {
        case .busy: throw FileTransferServiceError.busy
        case .settled(let digest): return digest
        case .unreachable: throw FileTransferServiceError.channelLost
        }
    }
}

private final class Clock: @unchecked Sendable {
    let lock = NSLock()
    var value = Date(timeIntervalSince1970: 1_791_000_000)
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private struct Harness {
    let root: URL
    let store: StateStore
    let service: FileTransferService
    let opener: Opener
    let clock: Clock
    let vmID = "vm-transfer"
    let runID = "2b0c4d1e-0000-4000-8000-000000000001"

    init(reopening existing: URL? = nil, window: Int64 = 4 << 20) async throws {
        root = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w04a1-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try StateStore(root: root)
        opener = Opener(); clock = Clock()
        let clock = self.clock
        service = FileTransferService(store: store, channels: opener, retentionSeconds: 3_600,
                                      pendingWindowBytes: window, now: { clock.now() })
        guard existing == nil else { return }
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
        _ = try await store.markRunReady(runID: runID, ownerInstanceID: "worker",
                                         completedAt: createdAt)
    }

    func body(_ direction: String = "to-guest", runID: String? = nil,
              maxTotal: Int64 = 1 << 20) -> Data {
        Data("""
        {"runId":"\(runID ?? self.runID)","direction":"\(direction)","guestPath":"/work/in",
         "limits":{"maxEntries":10,"maxTotalBytes":\(maxTotal),"maxEntryBytes":\(maxTotal)},
         "replacement":"fail-if-exists"}
        """.utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func tree() -> [TransferFrame] {
    let a = Data(repeating: 0x61, count: 150_000)
    let entries = [TransferEntry(path: "d", type: .directory, mode: 0o755), regular("d/a", a)]
    var frames: [TransferFrame] = entries.map { .entry($0) }
    var offset = 0
    while offset < a.count {
        let chunk = a[offset..<min(offset + 65_536, a.count)]
        frames.insert(.content(transferOffset: Int64(offset), entryOffset: Int64(offset),
                               bytes: Data(chunk)), at: frames.count)
        offset += chunk.count
    }
    frames.append(.manifest(digest: TransferManifest.digest(entries), entries: 2,
                            bytes: Int64(a.count)))
    return frames
}

private func waitFor(_ service: FileTransferService, _ id: String,
                     _ state: FileTransferState) async throws -> FileTransferRecord {
    for _ in 0..<400 {
        let record = try await service.status(id: id)
        if record.state == state { return record }
        try await Task.sleep(for: .milliseconds(5))
    }
    return try await service.status(id: id)
}

@Test func creationIsIdempotentCurrentRunBoundAndStrict() async throws {
    let h = try await Harness(); defer { h.remove() }
    let first = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: "k")
    let replay = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: "k")
    #expect(!first.replayed && replay.replayed && replay.transfer.id == first.transfer.id)
    await #expect(throws: (any Error).self) {
        _ = try await h.service.create(vmID: h.vmID, body: h.body("from-guest"), idempotencyKey: "k")
    }
    await #expect(throws: FileTransferServiceError.staleRun) {
        _ = try await h.service.create(
            vmID: h.vmID, body: h.body(runID: "2b0c4d1e-0000-4000-8000-0000000000ff"),
            idempotencyKey: nil)
    }
    for bad in [#"{"runId":"x"}"#,
                String(decoding: h.body(), as: UTF8.self).replacingOccurrences(of: "/work/in", with: "/work/../etc"),
                String(decoding: h.body(), as: UTF8.self).replacingOccurrences(of: "/work/in", with: "relative"),
                String(decoding: h.body(), as: UTF8.self).replacingOccurrences(of: "\"maxEntries\":10", with: "\"maxEntries\":0")] {
        await #expect(throws: FileTransferServiceError.self) {
            _ = try await h.service.create(vmID: h.vmID, body: Data(bad.utf8), idempotencyKey: nil)
        }
    }
    #expect(first.transfer.state == .pending && first.transfer.acknowledgedBytes == 0)
}

@Test func toGuestCompletesOnlyAfterTheReceiverAcknowledgesTheManifest() async throws {
    let h = try await Harness(); defer { h.remove() }
    let id = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await h.service.openToGuest(id: id, runID: h.runID)
    let frames = tree()
    for frame in frames.dropLast() { try await h.service.pushToGuest(id: id, frame: frame) }
    let streaming = try await h.service.status(id: id)
    #expect(streaming.state == .streaming && streaming.manifestDigest == nil)
    try await h.service.pushToGuest(id: id, frame: frames.last!)
    let done = try await waitFor(h.service, id, .completed)
    guard case .manifest(let digest, _, _) = frames.last! else { return }
    #expect(done.manifestDigest == digest && done.acknowledgedBytes == 150_000)
    #expect(done.acknowledgedEntries == 2 && done.finishedAt != nil)
    // Retention: status is explicit after expiry.
    h.clock.advance(3_601)
    await #expect(throws: FileTransferServiceError.expired) { _ = try await h.service.status(id: id) }
}

@Test func reconnectResumesAtTheReceiversExactOffset() async throws {
    let h = try await Harness(); defer { h.remove() }
    let id = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await h.service.openToGuest(id: id, runID: h.runID)
    let frames = tree()
    let channel = try #require(h.opener.channel(id) as? ReceiverChannel)
    await channel.setHold(true)
    for frame in frames.prefix(3) { try await h.service.pushToGuest(id: id, frame: frame) }
    // The client disconnects; on reconnect the service waits for the receiver.
    await channel.setHold(false)
    let resume = try await h.service.openToGuest(id: id, runID: h.runID)
    #expect(resume.acknowledgedBytes == 65_536 && resume.acknowledgedEntries == 2)
    #expect(resume.openEntryPath == "d/a" && resume.openEntryOffset == 65_536)
    // Resending an already-stored range is refused; it would duplicate bytes.
    await #expect(throws: TransferError.self) {
        try await h.service.pushToGuest(id: id, frame: frames[2])
    }
    let failed = try await waitFor(h.service, id, .failed)
    #expect(failed.errorCode == "TRANSFER_OFFSET" && failed.manifestDigest == nil)
    #expect(failed.acknowledgedBytes == 65_536)
}

@Test func resumeRightAfterAnEntryCountsThatEntry() async throws {
    let h = try await Harness(); defer { h.remove() }
    let id = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await h.service.openToGuest(id: id, runID: h.runID)
    let frames = tree()
    let channel = try #require(h.opener.channel(id) as? ReceiverChannel)
    await channel.setHold(true)
    // Only the directory entry was sent: no bytes are outstanding.
    try await h.service.pushToGuest(id: id, frame: frames[0])
    let resume = try await h.service.openToGuest(id: id, runID: h.runID)
    #expect(resume.acknowledgedBytes == 0 && resume.acknowledgedEntries == 1)
    #expect(resume.openEntryPath == nil)
    await channel.setHold(false)
    for frame in frames.dropFirst(Int(resume.acknowledgedEntries)) {
        try await h.service.pushToGuest(id: id, frame: frame)
    }
    #expect(try await waitFor(h.service, id, .completed).state == .completed)
}

@Test func resumedStreamCompletesWithoutDuplicates() async throws {
    let h = try await Harness(); defer { h.remove() }
    let id = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await h.service.openToGuest(id: id, runID: h.runID)
    let frames = tree()
    for frame in frames.prefix(3) { try await h.service.pushToGuest(id: id, frame: frame) }
    let resume = try await h.service.openToGuest(id: id, runID: h.runID)
    #expect(resume.openEntryOffset == 65_536)
    for frame in frames.dropFirst(3) { try await h.service.pushToGuest(id: id, frame: frame) }
    let done = try await waitFor(h.service, id, .completed)
    #expect(done.acknowledgedBytes == 150_000)
    let channel = try #require(h.opener.channel(id) as? ReceiverChannel)
    let contentFrames = await channel.received.filter {
        if case .content = $0 { return true } else { return false }
    }
    #expect(contentFrames.count == 3, "each range delivered exactly once")
}

@Test func cancelAndFailuresAreDurableAndNeverComplete() async throws {
    let h = try await Harness(); defer { h.remove() }
    let id = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await h.service.openToGuest(id: id, runID: h.runID)
    try await h.service.pushToGuest(id: id, frame: tree()[0])
    let cancelled = try await h.service.cancel(id: id)
    #expect(cancelled.state == .cancelled && cancelled.errorCode == "TRANSFER_CANCELLED")
    await #expect(throws: FileTransferServiceError.terminal(.cancelled)) {
        _ = try await h.service.cancel(id: id)
    }
    await #expect(throws: (any Error).self) {
        try await h.service.pushToGuest(id: id, frame: tree()[1])
    }
    // Wrong run and direction are refused before any channel work.
    let other = try await h.service.create(vmID: h.vmID, body: h.body("from-guest"),
                                           idempotencyKey: nil).transfer.id
    await #expect(throws: FileTransferServiceError.wrongDirection) {
        _ = try await h.service.openToGuest(id: other, runID: h.runID)
    }
    await #expect(throws: FileTransferServiceError.staleRun) {
        try await h.service.openFromGuest(id: other, runID: "2b0c4d1e-0000-4000-8000-0000000000ff")
    }
}

@Test func fromGuestCompletesOnlyOnTheExactManifestAcknowledgement() async throws {
    for honest in [true, false] {
        let h = try await Harness(); defer { h.remove() }
        let frames = tree()
        h.opener.makeSender = frames
        let id = try await h.service.create(vmID: h.vmID, body: h.body("from-guest"),
                                            idempotencyKey: nil).transfer.id
        try await h.service.openFromGuest(id: id, runID: h.runID)
        var manifest: String?
        for _ in frames {
            let frame = try await h.service.nextFromGuest(id: id)
            if case .content(let offset, _, let bytes) = frame {
                try await h.service.acknowledgeFromGuest(
                    id: id, frame: .ack(bytes: offset + Int64(bytes.count), entries: 2))
            }
            if case .manifest(let digest, _, _) = frame { manifest = digest }
        }
        let digest = try #require(manifest)
        if honest {
            try await h.service.acknowledgeFromGuest(id: id, frame: .manifestAck(digest: digest))
            let done = try await h.service.status(id: id)
            #expect(done.state == .completed && done.manifestDigest == digest)
        } else {
            await #expect(throws: TransferError.self) {
                try await h.service.acknowledgeFromGuest(
                    id: id, frame: .manifestAck(digest: "sha256:" + String(repeating: "1", count: 64)))
            }
            let failed = try await h.service.status(id: id)
            #expect(failed.state == .failed && failed.errorCode == "TRANSFER_MANIFEST")
        }
    }
}

@Test func fromGuestRejectsAHostileSender() async throws {
    let h = try await Harness(); defer { h.remove() }
    var frames = tree()
    frames.insert(.entry(TransferEntry(path: "../escape", type: .directory, mode: 0o755)), at: 0)
    h.opener.makeSender = frames
    let id = try await h.service.create(vmID: h.vmID, body: h.body("from-guest"),
                                        idempotencyKey: nil).transfer.id
    try await h.service.openFromGuest(id: id, runID: h.runID)
    await #expect(throws: TransferError.self) { _ = try await h.service.nextFromGuest(id: id) }
    #expect(try await h.service.status(id: id).errorCode == "TRANSFER_INVALID_PATH")
}

@Test func stateV7MatchesFrozenContract() throws {
    let file = URL(fileURLWithPath: #filePath)
    let repository = file.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 7) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v7.sql")))
}

@Test func pushesWaitForReceiverCreditBeyondTheWindow() async throws {
    let h = try await Harness(window: 65_536); defer { h.remove() }
    let id = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await h.service.openToGuest(id: id, runID: h.runID)
    let frames = tree()
    let channel = try #require(h.opener.channel(id) as? ReceiverChannel)
    await channel.setHold(true)
    for frame in frames.prefix(3) { try await h.service.pushToGuest(id: id, frame: frame) }
    // A second content frame would exceed one window of unacknowledged bytes.
    let blocked = Task { try await h.service.pushToGuest(id: id, frame: frames[3]) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(await channel.received.count == 3, "no frame beyond the window was sent")
    // A concurrent push is refused rather than interleaved.
    await #expect(throws: TransferError.self) {
        try await h.service.pushToGuest(id: id, frame: frames[4])
    }
    await channel.setHold(false)
    try await blocked.value
    #expect(await channel.received.count == 4)
    try await h.service.pushToGuest(id: id, frame: frames[4])
    try await h.service.pushToGuest(id: id, frame: frames[5])
    #expect(try await waitFor(h.service, id, .completed).acknowledgedBytes == 150_000)
}

@Test func reopenedManagerFailsInterruptedStreamsAndKeepsOthers() async throws {
    let root: URL
    let streaming: String, pending: String, completed: String
    do {
        let h = try await Harness()
        root = h.root
        streaming = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: "s")
            .transfer.id
        pending = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: "p")
            .transfer.id
        completed = try await h.service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil)
            .transfer.id
        _ = try await h.service.openToGuest(id: streaming, runID: h.runID)
        for frame in tree().prefix(3) { try await h.service.pushToGuest(id: streaming, frame: frame) }
        _ = try await waitForBytes(h.service, streaming, 65_536)
        _ = try await h.service.openToGuest(id: completed, runID: h.runID)
        for frame in tree() { try await h.service.pushToGuest(id: completed, frame: frame) }
        _ = try await waitFor(h.service, completed, .completed)
        await h.opener.channel(streaming)?.close()
    }
    let h = try await Harness(reopening: root); defer { h.remove() }
    // Before recovery, an in-flight stream cannot be reopened from a fresh shadow.
    await #expect(throws: FileTransferServiceError.channelLost) {
        _ = try await h.service.openToGuest(id: streaming, runID: h.runID)
    }
    let recovered = try await h.service.recoverInterrupted()
    #expect(recovered.map(\.id) == [streaming])
    let failed = try await h.service.status(id: streaming)
    #expect(failed.state == .failed && failed.errorCode == "TRANSFER_INTERRUPTED")
    #expect(failed.manifestDigest == nil && failed.acknowledgedBytes == 65_536)
    #expect(try await h.service.status(id: pending).state == .pending)
    #expect(try await h.service.status(id: completed).state == .completed)
    // A pending transfer still opens and completes after the restart.
    _ = try await h.service.openToGuest(id: pending, runID: h.runID)
    for frame in tree() { try await h.service.pushToGuest(id: pending, frame: frame) }
    #expect(try await waitFor(h.service, pending, .completed).acknowledgedEntries == 2)
}

@Test func restartSettlesCommittingToGuestTransfersWithTheReceiver() async throws {
    let h = try await Harness(); defer { h.remove() }
    func inFlight(_ key: String, _ direction: String = "to-guest",
                  committing: Bool = true) async throws -> String {
        let id = try await h.service.create(vmID: h.vmID, body: h.body(direction),
                                            idempotencyKey: key).transfer.id
        _ = try await h.store.advanceFileTransfer(
            id: id, state: .streaming, acknowledgedBytes: 0, acknowledgedEntries: 0, at: createdAt)
        if committing {
            _ = try await h.store.advanceFileTransfer(
                id: id, state: .committing, acknowledgedBytes: 0, acknowledgedEntries: 0,
                at: createdAt)
        }
        return id
    }
    let published = try await inFlight("published")
    let unpublished = try await inFlight("unpublished")
    let slow = try await inFlight("slow")
    let unreachable = try await inFlight("unreachable")
    let streaming = try await inFlight("streaming", committing: false)
    let fromGuest = try await inFlight("from-guest", "from-guest")
    let digest = "sha256:" + String(repeating: "ab", count: 32)
    h.opener.lock.withLock {
        h.opener.reconciliations = [
            published: [.settled(digest)], unpublished: [.settled(nil)],
            slow: [.busy, .busy, .settled(digest)], unreachable: [.unreachable],
        ]
    }
    let recovered = try await h.service.recoverInterrupted()
    #expect(Set(recovered.map(\.id)) == [published, unpublished, slow, unreachable, streaming, fromGuest])
    for id in [published, slow] {
        let record = try await h.service.status(id: id)
        #expect(record.state == .completed && record.manifestDigest == digest)
    }
    for id in [unpublished, unreachable, streaming, fromGuest] {
        let record = try await h.service.status(id: id)
        #expect(record.state == .failed && record.errorCode == "TRANSFER_INTERRUPTED"
                && record.manifestDigest == nil)
    }
    // Only committing to-guest transfers are asked; a busy worker is retried.
    let asked = h.opener.lock.withLock { h.opener.reconciled }
    #expect(asked.sorted() == [published, unpublished, slow, slow, slow, unreachable].sorted())
}

private func waitForBytes(_ service: FileTransferService, _ id: String,
                          _ bytes: Int64) async throws -> FileTransferRecord {
    for _ in 0..<400 {
        let record = try await service.status(id: id)
        if record.acknowledgedBytes >= bytes { return record }
        try await Task.sleep(for: .milliseconds(5))
    }
    return try await service.status(id: id)
}

/// A receiver that reports a precise error and closes while the client is
/// still sending.
private actor ReportingThenClosedChannel: TransferChannel {
    private var sent = 0
    private var errorDelivered = false
    func send(_ frame: TransferFrame) async throws {
        sent += 1
        if sent > 1 { throw FileTransferServiceError.channelLost }
    }
    func receive() async throws -> TransferFrame {
        guard !errorDelivered else { throw FileTransferServiceError.channelLost }
        try await Task.sleep(for: .milliseconds(100))
        errorDelivered = true
        return .error(code: "TRANSFER_EXISTS")
    }
    func close() async {}
}

private struct ReportingOpener: TransferChannelOpening {
    func open(_ transfer: FileTransferRecord) async throws -> any TransferChannel {
        ReportingThenClosedChannel()
    }
}

@Test func aFailedSendKeepsTheReceiversPreciseError() async throws {
    let h = try await Harness(); defer { h.remove() }
    let service = FileTransferService(store: h.store, channels: ReportingOpener())
    let id = try await service.create(vmID: h.vmID, body: h.body(), idempotencyKey: nil).transfer.id
    _ = try await service.openToGuest(id: id, runID: h.runID)
    let frames = tree()
    try await service.pushToGuest(id: id, frame: frames[0])
    await #expect(throws: FileTransferServiceError.channelLost) {
        try await service.pushToGuest(id: id, frame: frames[1])
    }
    let record = try await service.status(id: id)
    #expect(record.state == .failed && record.errorCode == "TRANSFER_EXISTS")
}
