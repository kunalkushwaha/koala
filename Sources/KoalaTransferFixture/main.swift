import CryptoKit
import Foundation
import KoalaCore
import KoalaTransfer

// W04A1 fixture: drives the production FileTransferService and StateStore
// through every ledger outcome over reference-receiver channels, then leaves
// the database for an independent validator.

func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
func regular(_ path: String, _ bytes: Data) -> TransferEntry {
    TransferEntry(path: path, type: .regular, mode: 0o644, size: Int64(bytes.count),
                  sha256: digest(bytes))
}

/// A channel whose far side is the reference receiver: it acknowledges each
/// stored frame and answers the manifest with its own digest.
actor ReceiverChannel: TransferChannel {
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
actor SenderChannel: TransferChannel {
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

final class Opener: TransferChannelOpening, @unchecked Sendable {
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
}


func tree() -> [TransferFrame] {
    let a = Data(repeating: 0x61, count: 150_000)
    let entries = [TransferEntry(path: "d", type: .directory, mode: 0o755), regular("d/a", a)]
    var frames: [TransferFrame] = entries.map { .entry($0) }
    var offset = 0
    while offset < a.count {
        let chunk = a[offset..<min(offset + 65_536, a.count)]
        frames.append(.content(transferOffset: Int64(offset), entryOffset: Int64(offset),
                               bytes: Data(chunk)))
        offset += chunk.count
    }
    frames.append(.manifest(digest: TransferManifest.digest(entries), entries: 2,
                            bytes: Int64(a.count)))
    return frames
}

struct Outcome: Codable { let name: String; let transferID: String; let note: String }

@main
struct KoalaTransferFixture {
    static func main() async {
        do { try await run() } catch {
            FileHandle.standardError.write(Data("transfer fixture failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = try StateStore(root: output.appendingPathComponent("state"))
        let vmID = "vm-transfer", runID = "2b0c4d1e-0000-4000-8000-000000000001"
        let at = "2026-10-04T00:00:00.000Z"
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{}".utf8), imageDigest: "sha256:i", runtimeDigest: "sha256:r",
            profileID: "lean", operationID: "create", createdAt: at))
        _ = try await store.completeCreation(vmID: vmID, operationID: "create", completedAt: at)
        _ = try await store.beginAdmittedRun(RunCreation(
            id: runID, vmID: vmID, operationID: "start", ownerInstanceID: "worker", ownerPID: 1,
            ownerStartIdentity: "1:1", createdAt: at, leases: [], reservations: [
                RunReservation(id: "m", kind: .guestMemory, bytes: 1),
                RunReservation(id: "o", kind: .hostOverhead, bytes: 1),
                RunReservation(id: "g", kind: .diskGrowth, bytes: 1),
            ]), capacity: AdmissionCapacity(
                physicalMemoryBytes: 10, memoryReserveBytes: 0, filesystemCapacityBytes: 10,
                filesystemAvailableBytes: 10, diskReserveBytes: 0))
        _ = try await store.markRunReady(runID: runID, ownerInstanceID: "worker", completedAt: at)
        let opener = Opener()
        let service = FileTransferService(store: store, channels: opener)
        func body(_ direction: String) -> Data {
            Data(("{\"runId\":\"\(runID)\",\"direction\":\"\(direction)\",\"guestPath\":\"/work\","
                + "\"limits\":{\"maxEntries\":10,\"maxTotalBytes\":1048576,\"maxEntryBytes\":1048576},"
                + "\"replacement\":\"fail-if-exists\"}").utf8)
        }
        var outcomes: [Outcome] = []
        let frames = tree()

        // Completed, resumed mid-entry, with an idempotent replay.
        let completed = try await service.create(vmID: vmID, body: body("to-guest"), idempotencyKey: "k1")
        let replay = try await service.create(vmID: vmID, body: body("to-guest"), idempotencyKey: "k1")
        guard replay.replayed, replay.transfer.id == completed.transfer.id else {
            throw FileTransferServiceError.invalidRequest("replay")
        }
        _ = try await service.openToGuest(id: completed.transfer.id, runID: runID)
        for frame in frames.prefix(3) { try await service.pushToGuest(id: completed.transfer.id, frame: frame) }
        let resume = try await service.openToGuest(id: completed.transfer.id, runID: runID)
        for frame in frames.dropFirst(3) { try await service.pushToGuest(id: completed.transfer.id, frame: frame) }
        for _ in 0..<400 {
            if try await service.status(id: completed.transfer.id).state == .completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        outcomes.append(Outcome(name: "completed", transferID: completed.transfer.id,
                                note: "resumed at \(resume.openEntryOffset ?? -1)"))

        // Offset violation fails without completion.
        let violated = try await service.create(vmID: vmID, body: body("to-guest"), idempotencyKey: nil)
        _ = try await service.openToGuest(id: violated.transfer.id, runID: runID)
        for frame in frames.prefix(3) { try await service.pushToGuest(id: violated.transfer.id, frame: frame) }
        try? await service.pushToGuest(id: violated.transfer.id, frame: frames[2])
        outcomes.append(Outcome(name: "offset-violation", transferID: violated.transfer.id, note: ""))

        // Cancelled mid-stream.
        let cancelled = try await service.create(vmID: vmID, body: body("to-guest"), idempotencyKey: "k2")
        _ = try await service.openToGuest(id: cancelled.transfer.id, runID: runID)
        try await service.pushToGuest(id: cancelled.transfer.id, frame: frames[0])
        _ = try await service.cancel(id: cancelled.transfer.id)
        outcomes.append(Outcome(name: "cancelled", transferID: cancelled.transfer.id, note: ""))

        // From-guest completion on the exact manifest acknowledgement.
        opener.makeSender = frames
        let fromGuest = try await service.create(vmID: vmID, body: body("from-guest"), idempotencyKey: nil)
        try await service.openFromGuest(id: fromGuest.transfer.id, runID: runID)
        var manifest = ""
        for _ in frames {
            let frame = try await service.nextFromGuest(id: fromGuest.transfer.id)
            if case .content(let offset, _, let bytes) = frame {
                try await service.acknowledgeFromGuest(
                    id: fromGuest.transfer.id, frame: .ack(bytes: offset + Int64(bytes.count), entries: 2))
            }
            if case .manifest(let value, _, _) = frame { manifest = value }
        }
        try await service.acknowledgeFromGuest(id: fromGuest.transfer.id, frame: .manifestAck(digest: manifest))
        outcomes.append(Outcome(name: "from-guest", transferID: fromGuest.transfer.id, note: manifest))

        // A stale run never creates a record.
        do {
            _ = try await service.create(vmID: vmID, body: Data(String(decoding: body("to-guest"),
                as: UTF8.self).replacingOccurrences(of: runID, with: "2b0c4d1e-0000-4000-8000-0000000000ff").utf8),
                idempotencyKey: nil)
            throw FileTransferServiceError.invalidRequest("stale accepted")
        } catch FileTransferServiceError.staleRun {}
        outcomes.append(Outcome(name: "stale-run-refused", transferID: "", note: "STALE_RUN"))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(["database": [output.appendingPathComponent("state/state.sqlite3").path],
                            "manifest": [TransferManifest.digest(
                                [TransferEntry(path: "d", type: .directory, mode: 0o755),
                                 regular("d/a", Data(repeating: 0x61, count: 150_000))])]])
            .write(to: output.appendingPathComponent("paths.json"))
        try encoder.encode(outcomes).write(to: output.appendingPathComponent("outcomes.json"))
        print("transfer fixture: \(outcomes.count) outcomes")
    }
}
