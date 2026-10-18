import CryptoKit
import Foundation
import KoalaCore
@_exported import KoalaTransferHost

/// A reliable, ordered frame channel to the transfer's other side (the guest
/// agent through the worker; W04A2). Breaking it fails the transfer.
public protocol TransferChannel: Sendable {
    func send(_ frame: TransferFrame) async throws
    func receive() async throws -> TransferFrame
    func close() async
}

public protocol TransferChannelOpening: Sendable {
    func open(_ transfer: FileTransferRecord) async throws -> any TransferChannel
    /// The receiver's settled outcome for a to-guest transfer whose manager
    /// stopped while committing: the published manifest digest, or nil when
    /// nothing was published. Throws `busy` while the old relay is ending.
    func reconcile(_ transfer: FileTransferRecord) async throws -> String?
}

extension TransferChannelOpening {
    public func reconcile(_ transfer: FileTransferRecord) async throws -> String? {
        throw FileTransferServiceError.channelLost
    }
}

public enum FileTransferServiceError: Error, Equatable, Sendable {
    case invalidRequest(String)
    case expired
    case terminal(FileTransferState)
    case wrongDirection
    case staleRun
    case channelLost
    /// The worker has no free transfer slot; retry later.
    case busy
}

/// Where a reconnecting to-guest client must continue: the next entry index
/// to send and, if an entry is open, its path and in-entry offset.
public struct FileTransferResume: Codable, Equatable, Sendable {
    public let acknowledgedBytes: Int64
    public let acknowledgedEntries: Int64
    public let openEntryPath: String?
    public let openEntryOffset: Int64?
}

public actor FileTransferService {
    private let store: StateStore
    private let channels: any TransferChannelOpening
    private let retentionSeconds: TimeInterval
    private let now: @Sendable () -> Date
    /// Bytes the receiver may hold unacknowledged before a push waits for credit.
    private let pendingWindowBytes: Int64
    private var sessions: [String: Session] = [:]

    private final class Session: @unchecked Sendable {
        let channel: any TransferChannel
        var shadow: TransferReceiver
        var acknowledgedBytes: Int64 = 0
        var acknowledgedEntries: Int64 = 0
        var manifestDigest: String?
        var pushing = false
        var reader: Task<Void, Never>?
        var ackWaiters: [CheckedContinuation<Void, Never>] = []
        init(channel: any TransferChannel, shadow: TransferReceiver) {
            self.channel = channel; self.shadow = shadow
        }
    }

    public init(
        store: StateStore, channels: any TransferChannelOpening,
        retentionSeconds: TimeInterval = 86_400, pendingWindowBytes: Int64 = 4 << 20,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store; self.channels = channels
        self.pendingWindowBytes = max(pendingWindowBytes, Int64(TransferFrame.maximumContentBytes))
        self.retentionSeconds = retentionSeconds; self.now = now
    }

    // MARK: Requests

    public struct Request: Decodable, Sendable {
        public let runId: String
        public let direction: FileTransferDirection
        public let guestPath: String
        public let limits: FileTransferLimits
        public let replacement: FileTransferReplacement
    }

    public func create(
        vmID: String, body: Data, idempotencyKey: String?,
        transferID: String = UUID().uuidString.lowercased(),
        operationID: String = UUID().uuidString.lowercased()
    ) async throws -> FileTransferAcceptance {
        let request: Request
        do {
            guard let object = try BoundedJSON.object(body) as? [String: Any],
                  Set(object.keys) == ["runId", "direction", "guestPath", "limits", "replacement"],
                  let limits = object["limits"] as? [String: Any],
                  Set(limits.keys) == ["maxEntries", "maxTotalBytes", "maxEntryBytes"] else {
                throw FileTransferServiceError.invalidRequest("fields")
            }
            request = try JSONDecoder().decode(Request.self, from: body)
        } catch let error as FileTransferServiceError {
            throw error
        } catch {
            throw FileTransferServiceError.invalidRequest("body")
        }
        try Self.validate(request)
        let digest = idempotencyKey.map { _ in
            "sha256:" + SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        }
        do {
            return try await store.createFileTransfer(FileTransferCreation(
                id: transferID, operationID: operationID, vmID: vmID, runID: request.runId,
                direction: request.direction, guestPath: request.guestPath,
                limits: request.limits, replacement: request.replacement,
                createdAt: Self.timestamp(now()), idempotencyKey: idempotencyKey,
                requestDigest: digest))
        } catch StateStoreError.invalidState("STALE_RUN") {
            throw FileTransferServiceError.staleRun
        }
    }

    static func validate(_ request: Request) throws {
        let path = request.guestPath
        guard path.hasPrefix("/"), path.utf8.count <= TransferPath.maximumBytes,
              !path.utf8.contains(0), path == "/" || !path.hasSuffix("/") else {
            throw FileTransferServiceError.invalidRequest("guestPath")
        }
        if path != "/" {
            do { _ = try TransferPath.components(String(path.dropFirst())) }
            catch { throw FileTransferServiceError.invalidRequest("guestPath") }
        }
        let limits = request.limits
        guard (1...100_000).contains(limits.maxEntries),
              (0...(1 << 36)).contains(limits.maxTotalBytes),
              (0...limits.maxTotalBytes).contains(limits.maxEntryBytes) else {
            throw FileTransferServiceError.invalidRequest("limits")
        }
        guard UUID(uuidString: request.runId)?.uuidString.lowercased() == request.runId else {
            throw FileTransferServiceError.invalidRequest("runId")
        }
    }

    /// Status survives VM cleanup until its retention expiry.
    public func status(id: String) async throws -> FileTransferRecord {
        let record = try await store.fileTransfer(id: id)
        if let until = record.retainUntil.flatMap(Self.parse), until <= now() {
            throw FileTransferServiceError.expired
        }
        return record
    }

    public func cancel(id: String) async throws -> FileTransferRecord {
        let record = try await status(id: id)
        guard !record.state.isTerminal else { throw FileTransferServiceError.terminal(record.state) }
        if let session = sessions.removeValue(forKey: id) {
            session.reader?.cancel()
            try? await session.channel.send(.error(code: "TRANSFER_CANCELLED"))
            await session.channel.close()
        }
        return try await store.endFileTransfer(
            id: id, cancelled: true, errorCode: "TRANSFER_CANCELLED",
            at: Self.timestamp(now()), retainUntil: retention())
    }

    /// Fails a transfer whose client stream is gone and cannot resume.
    public func abandon(id: String, code: String) async {
        guard let record = try? await store.fileTransfer(id: id), !record.state.isTerminal else {
            return
        }
        await fail(id: id, code: code)
    }

    /// S04A2B2: a to-guest transfer whose client left mid-stream and never
    /// reattached (a new `koala cp` is a new transfer). One still `streaming`
    /// fails, which closes the guest's channel so its agent removes its
    /// staging; a `committing` one settles with the receiver as before.
    public func abandonDetached(id: String) async {
        guard let record = try? await store.fileTransfer(id: id), record.state == .streaming else { return }
        await fail(id: id, code: "TRANSFER_CHANNEL_LOST")
    }

    /// Startup recovery: in-flight streams cannot outlive the manager process.
    @discardableResult
    ///
    /// A to-guest transfer that was committing may have been published by the
    /// guest after this manager stopped; its outcome is settled with the
    /// receiver so status never disagrees with the destination. Everything
    /// else in flight fails with `TRANSFER_INTERRUPTED`.
    public func recoverInterrupted() async throws -> [FileTransferRecord] {
        let committing = try await store.interruptedFileTransfers()
            .filter { $0.direction == .toGuest && $0.state == .committing }
        let channels = self.channels
        let deadline = Self.reconcileDeadline
        let outcomes = await withTaskGroup(of: (String, String?).self) { group in
            for record in committing {
                group.addTask { (record.id, await Self.reconcile(record, channels, deadline)) }
            }
            var values: [(String, String?)] = []
            for await value in group { values.append(value) }
            return values
        }
        var settled: [FileTransferRecord] = []
        for case let (id, digest?) in outcomes.sorted(by: { $0.0 < $1.0 }) {
            settled.append(try await store.completeFileTransfer(
                id: id, manifestDigest: digest, at: Self.timestamp(now()),
                retainUntil: retention()))
        }
        return settled + (try await store.failInterruptedFileTransfers(
            at: Self.timestamp(now()), retainUntil: retention()))
    }

    /// Covers the worker's relay exit grace (10 s) plus the guest `recover`
    /// (bounded at 30 s) while the previous relay still holds the transfer.
    static let reconcileDeadline: Duration = .seconds(60)

    private static func reconcile(_ record: FileTransferRecord, _ channels: any TransferChannelOpening,
                                  _ deadline: Duration) async -> String? {
        let clock = ContinuousClock()
        let end = clock.now + deadline
        while clock.now < end {
            do { return try await channels.reconcile(record) }
            catch FileTransferServiceError.busy {
                try? await Task.sleep(for: .milliseconds(250))
            } catch { return nil }
        }
        return nil
    }

    // MARK: To-guest stream

    /// Opens or resumes a to-guest stream. A reconnecting client continues at
    /// the receiver's acknowledged position, never ahead of it or behind it.
    public func openToGuest(id: String, runID: String) async throws -> FileTransferResume {
        let record = try await status(id: id)
        guard record.direction == .toGuest else { throw FileTransferServiceError.wrongDirection }
        guard record.runID == runID else { throw FileTransferServiceError.staleRun }
        guard !record.state.isTerminal else { throw FileTransferServiceError.terminal(record.state) }
        let session: Session
        if let existing = sessions[id] {
            session = existing
            try await existing.channel.send(.query)
            // Both totals: after an entry frame no bytes are outstanding, but
            // the entry may not yet be acknowledged.
            await waitForAcknowledgement(session, bytes: session.shadow.transferOffset,
                                         entries: Int64(session.shadow.entries.count))
        } else {
            // Without a live session the receiver's position is unknown.
            guard record.state == .pending else { throw FileTransferServiceError.channelLost }
            session = Session(
                channel: try await channels.open(record),
                shadow: TransferReceiver(
                    maxEntries: record.limits.maxEntries,
                    maxTotalBytes: record.limits.maxTotalBytes,
                    maxEntryBytes: record.limits.maxEntryBytes))
            sessions[id] = session
            startReader(id: id, session: session)
            _ = try await store.advanceFileTransfer(
                id: id, state: .streaming, acknowledgedBytes: 0, acknowledgedEntries: 0,
                at: Self.timestamp(now()))
        }
        guard sessions[id] != nil else { throw FileTransferServiceError.channelLost }
        let open = session.shadow.openEntry
        return FileTransferResume(
            acknowledgedBytes: session.acknowledgedBytes,
            acknowledgedEntries: session.acknowledgedEntries,
            openEntryPath: open?.path, openEntryOffset: open?.received)
    }

    /// Validates one client frame against the transfer rules, then forwards it.
    public func pushToGuest(id: String, frame: TransferFrame) async throws {
        guard let session = sessions[id] else {
            let record = try await status(id: id)
            throw record.state.isTerminal
                ? FileTransferServiceError.terminal(record.state)
                : FileTransferServiceError.channelLost
        }
        // One push at a time per stream; a concurrent push is refused, not interleaved.
        guard !session.pushing else { throw TransferError.invalidFrame("concurrent push") }
        session.pushing = true
        defer { session.pushing = false }
        if case .content(_, _, let bytes) = frame {
            // Credit: wait until the receiver has acknowledged enough to keep
            // at most one window of unacknowledged content in flight.
            await waitForAcknowledgement(
                session, bytes: session.shadow.transferOffset + Int64(bytes.count) - pendingWindowBytes)
            guard sessions[id] === session else {
                let record = try await status(id: id)
                throw FileTransferServiceError.terminal(record.state)
            }
        }
        do {
            try session.shadow.accept(frame)
        } catch let error as TransferError {
            await fail(id: id, code: error.code)
            throw error
        }
        if case .manifest = frame {
            _ = try await store.advanceFileTransfer(
                id: id, state: .committing, acknowledgedBytes: session.acknowledgedBytes,
                acknowledgedEntries: session.acknowledgedEntries, at: Self.timestamp(now()))
        }
        do { try await session.channel.send(frame) }
        catch {
            // The receiver may have closed after reporting a precise error;
            // let the reader record it before falling back to channel loss.
            if let reader = session.reader { await Self.await(reader, atMost: .seconds(2)) }
            await fail(id: id, code: "TRANSFER_CHANNEL_LOST")
            throw FileTransferServiceError.channelLost
        }
    }

    // MARK: From-guest stream

    /// Opens a from-guest stream; frames are validated before the client sees them.
    public func openFromGuest(id: String, runID: String) async throws {
        let record = try await status(id: id)
        guard record.direction == .fromGuest else { throw FileTransferServiceError.wrongDirection }
        guard record.runID == runID else { throw FileTransferServiceError.staleRun }
        guard !record.state.isTerminal else { throw FileTransferServiceError.terminal(record.state) }
        guard sessions[id] == nil else { return }
        guard record.state == .pending else { throw FileTransferServiceError.channelLost }
        let session = Session(
            channel: try await channels.open(record),
            shadow: TransferReceiver(
                maxEntries: record.limits.maxEntries, maxTotalBytes: record.limits.maxTotalBytes,
                maxEntryBytes: record.limits.maxEntryBytes))
        sessions[id] = session
        _ = try await store.advanceFileTransfer(
            id: id, state: .streaming, acknowledgedBytes: 0, acknowledgedEntries: 0,
            at: Self.timestamp(now()))
    }

    /// The next validated frame from the guest, for the client.
    public func nextFromGuest(id: String) async throws -> TransferFrame {
        guard let session = sessions[id] else { throw FileTransferServiceError.channelLost }
        let frame: TransferFrame
        do { frame = try await session.channel.receive() }
        catch {
            await fail(id: id, code: "TRANSFER_CHANNEL_LOST")
            throw FileTransferServiceError.channelLost
        }
        if case .error(let code) = frame {
            await fail(id: id, code: code)
            throw FileTransferServiceError.channelLost
        }
        do { try session.shadow.accept(frame) }
        catch let error as TransferError {
            await fail(id: id, code: error.code)
            throw error
        }
        if case .manifest(let digest, _, _) = frame {
            session.manifestDigest = digest
            _ = try await store.advanceFileTransfer(
                id: id, state: .committing, acknowledgedBytes: session.acknowledgedBytes,
                acknowledgedEntries: session.acknowledgedEntries, at: Self.timestamp(now()))
        }
        return frame
    }

    /// Records the client's acknowledgement of durably materialized progress,
    /// or completes the transfer on an exact manifest acknowledgement.
    public func acknowledgeFromGuest(id: String, frame: TransferFrame) async throws {
        guard let session = sessions[id] else { throw FileTransferServiceError.channelLost }
        switch frame {
        case .ack(let bytes, let entries):
            guard bytes <= session.shadow.transferOffset,
                  entries <= Int64(session.shadow.entries.count) else {
                throw TransferError.invalidFrame("acknowledgement ahead of stream")
            }
            session.acknowledgedBytes = bytes; session.acknowledgedEntries = entries
            _ = try await store.advanceFileTransfer(
                id: id, state: session.manifestDigest == nil ? .streaming : .committing,
                acknowledgedBytes: bytes, acknowledgedEntries: entries,
                at: Self.timestamp(now()))
            try await session.channel.send(frame)
        case .manifestAck(let digest):
            guard let expected = session.manifestDigest, digest == expected else {
                await fail(id: id, code: "TRANSFER_MANIFEST")
                throw TransferError.manifest("client acknowledged a different manifest")
            }
            try await session.channel.send(frame)
            sessions.removeValue(forKey: id)
            await session.channel.close()
            _ = try await store.completeFileTransfer(
                id: id, manifestDigest: digest, at: Self.timestamp(now()),
                retainUntil: retention())
        default:
            throw TransferError.invalidFrame("client acknowledgement kind")
        }
    }

    // MARK: Receiver acknowledgements (to-guest)

    private func startReader(id: String, session: Session) {
        session.reader = Task { [weak self] in
            while !Task.isCancelled {
                let frame: TransferFrame
                do { frame = try await session.channel.receive() }
                catch { await self?.fail(id: id, code: "TRANSFER_CHANNEL_LOST"); return }
                guard let self else { return }
                if await self.receiverFrame(id: id, session: session, frame: frame) { return }
            }
        }
    }

    /// Returns true when the session has ended.
    private func receiverFrame(id: String, session: Session, frame: TransferFrame) async -> Bool {
        switch frame {
        case .ack(let bytes, let entries):
            guard bytes >= session.acknowledgedBytes, entries >= session.acknowledgedEntries,
                  bytes <= session.shadow.transferOffset,
                  entries <= Int64(session.shadow.entries.count) else {
                await fail(id: id, code: "TRANSFER_PROTOCOL"); return true
            }
            session.acknowledgedBytes = bytes; session.acknowledgedEntries = entries
            let committing = session.shadow.manifestDigest != nil
            _ = try? await store.advanceFileTransfer(
                id: id, state: committing ? .committing : .streaming, acknowledgedBytes: bytes,
                acknowledgedEntries: entries, at: Self.timestamp(now()))
            let waiters = session.ackWaiters; session.ackWaiters = []
            for waiter in waiters { waiter.resume() }
            return false
        case .manifestAck(let digest):
            guard let expected = session.shadow.manifestDigest, digest == expected else {
                await fail(id: id, code: "TRANSFER_MANIFEST"); return true
            }
            sessions.removeValue(forKey: id)
            await session.channel.close()
            _ = try? await store.completeFileTransfer(
                id: id, manifestDigest: digest, at: Self.timestamp(now()),
                retainUntil: retention())
            let waiters = session.ackWaiters; session.ackWaiters = []
            for waiter in waiters { waiter.resume() }
            return true
        case .error(let code):
            await fail(id: id, code: code); return true
        default:
            await fail(id: id, code: "TRANSFER_PROTOCOL"); return true
        }
    }

    private func waitForAcknowledgement(_ session: Session, bytes: Int64, entries: Int64 = 0) async {
        while session.acknowledgedBytes < bytes || session.acknowledgedEntries < entries,
              sessions.values.contains(where: { $0 === session }) {
            await withCheckedContinuation { session.ackWaiters.append($0) }
        }
    }

    private func fail(id: String, code: String) async {
        if let session = sessions.removeValue(forKey: id) {
            session.reader?.cancel()
            await session.channel.close()
            let waiters = session.ackWaiters; session.ackWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        _ = try? await store.endFileTransfer(
            id: id, cancelled: false, errorCode: code, at: Self.timestamp(now()),
            retainUntil: retention())
    }

    /// Waits for `task` to finish, or for `limit`, whichever comes first.
    static func await(_ task: Task<Void, Never>, atMost limit: Duration) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
        }
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task { await task.value; if once.claim() { continuation.resume() } }
            Task { try? await Task.sleep(for: limit); if once.claim() { continuation.resume() } }
        }
    }

    private func retention() -> String {
        Self.timestamp(now().addingTimeInterval(retentionSeconds))
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parse(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }
}
