import Foundation
import KoalaAPI
import KoalaCore
@_exported import KoalaTransferHost
import KoalaManager

// The client file-transfer stream (docs/contracts/file-transfer-websocket.md):
// text frames carry W04A1 metadata JSON keyed by `kind`, binary frames carry
// the W04A1 content encoding.

private func json(_ object: [String: Any]) -> LocalWebSocketOutbound {
    .text((try? JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data())
}

private func metadata(_ frame: TransferFrame) -> LocalWebSocketOutbound? {
    (try? frame.encodedMetadata()).flatMap { $0 }.map { .text($0) }
}

private func attachedFrame(_ record: FileTransferRecord, resume: FileTransferResume?)
    -> LocalWebSocketOutbound {
    json([
        "kind": "attached", "transferId": record.id, "direction": record.direction.rawValue,
        "acknowledgedBytes": resume?.acknowledgedBytes ?? record.acknowledgedBytes,
        "acknowledgedEntries": resume?.acknowledgedEntries ?? record.acknowledgedEntries,
        "openEntryPath": resume?.openEntryPath ?? NSNull(),
        "openEntryOffset": resume?.openEntryOffset ?? NSNull(),
    ])
}

/// Reports progress and the terminal outcome from the durable ledger.
private actor OutcomeReporter {
    private let service: FileTransferService
    private let id: String
    private var last: (Int64, Int64)?
    private(set) var finished = false

    init(service: FileTransferService, id: String) { self.service = service; self.id = id }

    func report(includeProgress: Bool) async throws -> [LocalWebSocketOutbound] {
        guard !finished else { throw LocalWebSocketSessionFinished() }
        let record: FileTransferRecord
        do { record = try await service.status(id: id) } catch {
            finished = true
            return [json(["kind": "error", "code": "TRANSFER_EXPIRED"])]
        }
        var out: [LocalWebSocketOutbound] = []
        if includeProgress,
           last.map({ $0 != (record.acknowledgedBytes, record.acknowledgedEntries) }) ?? true {
            last = (record.acknowledgedBytes, record.acknowledgedEntries)
            out.append(json(["kind": "ack", "bytes": record.acknowledgedBytes,
                             "entries": record.acknowledgedEntries]))
        }
        switch record.state {
        case .completed:
            finished = true
            out.append(json(["kind": "completed", "manifestDigest": record.manifestDigest ?? ""]))
        case .failed, .cancelled:
            finished = true
            out.append(json(["kind": "error", "code": record.errorCode ?? "TRANSFER_FAILED"]))
        default: break
        }
        return out
    }
}

final class ToGuestStreamSession: LocalWebSocketSession, @unchecked Sendable {
    private let service: FileTransferService
    private let record: FileTransferRecord
    private let resume: FileTransferResume
    private let reporter: OutcomeReporter
    private let release: @Sendable () async -> Void

    init(service: FileTransferService, record: FileTransferRecord, resume: FileTransferResume,
         release: @escaping @Sendable () async -> Void) {
        self.service = service; self.record = record; self.resume = resume
        self.release = release
        reporter = OutcomeReporter(service: service, id: record.id)
    }

    var maximumBinaryFrameBytes: Int { 16 + TransferFrame.maximumContentBytes }
    /// Pushes wait for receiver credit; the socket is backpressured, not closed.
    var pausesReadingWhenBusy: Bool { true }

    func attached() async throws -> LocalWebSocketOutbound {
        attachedFrame(record, resume: resume)
    }

    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        let frame: TransferFrame
        do {
            switch message {
            case .text(let data):
                frame = try TransferFrame.decodeMetadata(data)
                switch frame {
                case .entry, .manifest: break
                default: throw TransferError.invalidFrame("client frame kind")
                }
            case .binary(let data):
                frame = try TransferFrame.decodeContent(data)
            }
        } catch {
            await service.abandon(id: record.id, code: "TRANSFER_PROTOCOL")
            return []
        }
        // A refused frame fails the transfer durably; poll reports the outcome.
        try? await service.pushToGuest(id: record.id, frame: frame)
        return []
    }

    func poll() async throws -> [LocalWebSocketOutbound] {
        try await reporter.report(includeProgress: true)
    }

    /// A to-guest transfer survives a client disconnect for a resuming reattach.
    func detach() async { await release() }
}

final class FromGuestStreamSession: LocalWebSocketSession, @unchecked Sendable {
    private let service: FileTransferService
    private let record: FileTransferRecord
    private let reporter: OutcomeReporter
    private let release: @Sendable () async -> Void
    private let lock = NSLock()
    private var sawManifest = false
    /// The latest client progress acknowledgement, applied on the next poll.
    private var pendingAck: TransferFrame?

    var pausesReadingWhenBusy: Bool { true }

    /// Frames forwarded per poll, bounded so slow guests still show progress.
    static let framesPerPoll = 32

    init(service: FileTransferService, record: FileTransferRecord,
         release: @escaping @Sendable () async -> Void) {
        self.service = service; self.record = record; self.release = release
        reporter = OutcomeReporter(service: service, id: record.id)
    }

    func attached() async throws -> LocalWebSocketOutbound {
        attachedFrame(record, resume: nil)
    }

    private func applyPendingAck() async {
        guard let ack = lock.withLock({ () -> TransferFrame? in
            defer { pendingAck = nil }
            return pendingAck
        }) else { return }
        // A refused acknowledgement fails the transfer; poll reports it.
        try? await service.acknowledgeFromGuest(id: record.id, frame: ack)
    }

    func poll() async throws -> [LocalWebSocketOutbound] {
        await applyPendingAck()
        let finished = await reporter.finished
        if finished || lock.withLock({ sawManifest }) {
            return try await reporter.report(includeProgress: false)
        }
        var out: [LocalWebSocketOutbound] = []
        for _ in 0..<Self.framesPerPoll {
            let frame: TransferFrame
            do { frame = try await service.nextFromGuest(id: record.id) } catch {
                return out + (try await reporter.report(includeProgress: false))
            }
            if case .content = frame, let data = frame.encodedContent() {
                out.append(.binary(data))
            } else if let text = metadata(frame) {
                out.append(text)
            }
            if case .manifest = frame {
                lock.withLock { sawManifest = true }
                break
            }
        }
        return out
    }

    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        guard case .text(let data) = message,
              let frame = try? TransferFrame.decodeMetadata(data) else {
            await service.abandon(id: record.id, code: "TRANSFER_PROTOCOL")
            return []
        }
        switch frame {
        case .ack:
            // Progress acknowledgements are coalesced so a fast client never
            // queues behind ledger writes.
            lock.withLock { pendingAck = frame }
        case .manifestAck:
            await applyPendingAck()
            try? await service.acknowledgeFromGuest(id: record.id, frame: frame)
        default:
            await service.abandon(id: record.id, code: "TRANSFER_PROTOCOL")
        }
        return []
    }

    /// There is no from-guest resume in v1: a lost client fails the transfer.
    func detach() async {
        await service.abandon(id: record.id, code: "TRANSFER_CHANNEL_LOST")
        await release()
    }
}

/// Admits client transfer streams: one attachment per transfer and a fixed
/// number of streams per server, independent of execution streams.
public actor FileTransferStreamAttacher: LocalWebSocketAttaching {
    public static let defaultMaximumStreams = 8
    /// S04A2B2: twice the CLI's reattach window (60 s).
    public static let defaultDetachedGrace: Duration = .seconds(120)

    private let service: FileTransferService
    private let maximumStreams: Int
    private let detachedGrace: Duration
    private var active: Set<String> = []
    /// Attachments per transfer, so a grace check knows whether one came back.
    private var generations: [String: Int] = [:]

    public init(service: FileTransferService, maximumStreams: Int = defaultMaximumStreams,
                detachedGrace: Duration = defaultDetachedGrace) {
        self.service = service; self.maximumStreams = maximumStreams; self.detachedGrace = detachedGrace
    }

    public func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        let parts = request.path.split(separator: "/")
        guard request.method == "GET", parts.count == 4, parts[0] == "v1",
              parts[1] == "file-transfers", parts[3] == "stream",
              Set(request.query.keys) == ["runId"], let runID = request.query["runId"],
              !runID.isEmpty else {
            return Self.failure(400, "INVALID_ARGUMENT", request)
        }
        let id = String(parts[2])
        guard !active.contains(id) else { return Self.failure(409, "TRANSFER_ATTACHED", request) }
        guard active.count < maximumStreams else {
            return .rejected(.failure(
                status: 429, code: "TRANSFER_BUSY", message: "No transfer stream capacity is available.",
                retryable: true, requestID: request.requestID))
        }
        let record: FileTransferRecord
        do { record = try await service.status(id: id) }
        catch FileTransferServiceError.expired { return Self.failure(410, "TRANSFER_EXPIRED", request) }
        catch { return Self.failure(404, "NOT_FOUND", request) }
        guard record.runID == runID else { return Self.failure(409, "STALE_RUN", request) }
        guard !record.state.isTerminal else { return Self.failure(409, "TRANSFER_TERMINAL", request) }
        // Re-check after the awaits above, then reserve.
        guard !active.contains(id) else { return Self.failure(409, "TRANSFER_ATTACHED", request) }
        guard active.count < maximumStreams else {
            return .rejected(.failure(
                status: 429, code: "TRANSFER_BUSY", message: "No transfer stream capacity is available.",
                retryable: true, requestID: request.requestID))
        }
        active.insert(id)
        let release: @Sendable () async -> Void = { [weak self] in await self?.release(id) }
        do {
            switch record.direction {
            case .toGuest:
                let resume = try await service.openToGuest(id: id, runID: runID)
                generations[id, default: 0] += 1
                let generation = generations[id] ?? 0
                let detached: @Sendable () async -> Void = { [weak self] in
                    await self?.release(id)
                    await self?.expireUnlessReattached(id, generation: generation)
                }
                return .accepted(ToGuestStreamSession(
                    service: service, record: record, resume: resume, release: detached))
            case .fromGuest:
                try await service.openFromGuest(id: id, runID: runID)
                return .accepted(FromGuestStreamSession(
                    service: service, record: record, release: release))
            }
        } catch {
            active.remove(id)
            return FileTransferRoutes.map(error, request).asAttachRejection
        }
    }

    private func release(_ id: String) { active.remove(id) }

    /// S04A2B2: after a to-guest stream detaches, waits the grace period; if
    /// no stream attached since, the transfer is abandoned (only one still
    /// `streaming`; a finished one is untouched).
    private func expireUnlessReattached(_ id: String, generation: Int) {
        let (service, grace) = (service, detachedGrace)
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self, await self.stillDetached(id, generation: generation) else { return }
            await service.abandonDetached(id: id)
        }
    }

    private func stillDetached(_ id: String, generation: Int) -> Bool {
        guard !active.contains(id), generations[id] == generation else { return false }
        generations[id] = nil
        return true
    }

    static func failure(_ status: Int, _ code: String, _ request: APIRequest)
        -> LocalWebSocketAttachResult {
        .rejected(FileTransferRoutes.failure(status, code, request))
    }
}

private extension APIResponse {
    var asAttachRejection: LocalWebSocketAttachResult { .rejected(self) }
}

/// Everything a manager mounts for file transfers.
public struct FileTransferServer: Sendable {
    public let service: FileTransferService
    public let streams: FileTransferStreamAttacher
    public let routes: [APIRoute]

    public init(store: StateStore, channels: any TransferChannelOpening,
                retentionSeconds: TimeInterval = 86_400,
                maximumStreams: Int = FileTransferStreamAttacher.defaultMaximumStreams,
                detachedGrace: Duration = FileTransferStreamAttacher.defaultDetachedGrace) {
        service = FileTransferService(store: store, channels: channels,
                                      retentionSeconds: retentionSeconds)
        streams = FileTransferStreamAttacher(service: service, maximumStreams: maximumStreams,
                                             detachedGrace: detachedGrace)
        routes = FileTransferRoutes.routes(service: service)
    }

    /// Startup recovery; call before serving.
    @discardableResult
    public func recover() async throws -> [FileTransferRecord] {
        try await service.recoverInterrupted()
    }
}

extension WorkerTransferChannelOpener {
    /// Resolves the worker for a transfer's run through the lifecycle. The VM
    /// is held only during the lookup; a later stop breaks the channel.
    public static func lifecycle(_ manager: LifecycleManager) -> WorkerTransferChannelOpener {
        WorkerTransferChannelOpener { vmID, runID in
            try await lifecycleTarget(manager, vmID: vmID, runID: runID)
        }
    }

    /// The ready worker serving `runID`, or an error when the VM is not
    /// running that run.
    public static func lifecycleTarget(
        _ manager: LifecycleManager, vmID: String, runID: String
    ) async throws -> WorkerTransferTarget {
        try await manager.withReadyWorker(vmID: vmID, runID: runID) { _, _, handle in
            WorkerTransferTarget(
                streamSocket: handle.streamSocket, reconnectSecret: handle.reconnectSecret,
                runID: handle.runID, workerInstanceID: handle.workerInstanceID)
        }
    }
}
