import KoalaSystem
import Foundation
import KoalaAPI
import KoalaCore
@_exported import KoalaTransferHost
import KoalaWorker

/// Where the worker serving a run's transfers listens.
public struct WorkerTransferTarget: Sendable, Equatable {
    public let streamSocket: URL
    public let reconnectSecret: Data
    public let runID: String
    public let workerInstanceID: String

    public init(streamSocket: URL, reconnectSecret: Data, runID: String, workerInstanceID: String) {
        self.streamSocket = streamSocket; self.reconnectSecret = reconnectSecret
        self.runID = runID; self.workerInstanceID = workerInstanceID
    }
}

/// Opens authenticated transfer channels to the worker serving a transfer's run.
public struct WorkerTransferChannelOpener: TransferChannelOpening {
    private let lookup: @Sendable (_ vmID: String, _ runID: String) async throws -> WorkerTransferTarget

    public init(lookup: @escaping @Sendable (String, String) async throws -> WorkerTransferTarget) {
        self.lookup = lookup
    }

    public func open(_ transfer: FileTransferRecord) async throws -> any TransferChannel {
        let descriptor = try await attach(transfer, direction: transfer.direction.rawValue,
                                          receiveTimeoutSeconds: 0)
        return WorkerTransferChannel(descriptor: descriptor, direction: transfer.direction)
    }

    public func reconcile(_ transfer: FileTransferRecord) async throws -> String? {
        guard transfer.direction == .toGuest else { throw FileTransferServiceError.wrongDirection }
        // The worker runs the guest's `recover` (bounded at 30 s) before replying.
        let link = SocketTransferLink(descriptor: try await attach(
            transfer, direction: "reconcile", receiveTimeoutSeconds: 90))
        defer { Task { await link.close() } }
        let body = try await link.receive()
        guard body.first == TransferAgentFraming.manifestAck || body.first == TransferAgentFraming.error
        else { throw FileTransferServiceError.channelLost }
        switch try TransferAgentCodec.decode(body) {
        case .manifestAck(let digest): return digest
        default: return nil
        }
    }

    /// Connects and completes the authenticated attach for `direction`.
    private func attach(_ transfer: FileTransferRecord, direction: String,
                        receiveTimeoutSeconds: Int) async throws -> Int32 {
        let target = try await lookup(transfer.vmID, transfer.runID)
        guard target.runID == transfer.runID else { throw FileTransferServiceError.staleRun }
        let authenticator = try ReconnectAuthenticator(
            secret: target.reconnectSecret, runID: target.runID)
        let nonce = ReconnectAuthenticator.makeNonce()
        var request = WorkerTransferAttachRequest(
            runId: target.runID, transferId: transfer.id, direction: direction,
            guestPath: transfer.guestPath, replacement: transfer.replacement.rawValue,
            maxEntries: transfer.limits.maxEntries, maxTotalBytes: transfer.limits.maxTotalBytes,
            maxEntryBytes: transfer.limits.maxEntryBytes, nonce: nonce)
        request.proof = authenticator.transferAttachProof(request)
        let attach = request
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let descriptor = try WorkerControlServer.connect(to: target.streamSocket)
                    do {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                        let data = try WorkerControlServer.exchange(
                            try encoder.encode(attach), on: descriptor)
                        if data == WorkerTransferEndpoint.busyHint {
                            throw FileTransferServiceError.busy
                        }
                        let canonical = try StrictJSON.canonicalObject(
                            data, allowedTopLevelKeys: WorkerTransferAttachResponse.keys)
                        let response = try JSONDecoder().decode(
                            WorkerTransferAttachResponse.self, from: canonical)
                        guard response.workerInstanceId == target.workerInstanceID,
                              response.transferId == transfer.id,
                              authenticator.verifyTransferAttachResponse(response, nonce: nonce)
                        else { throw FileTransferServiceError.channelLost }
                        var timeout = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
                        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                       socklen_t(MemoryLayout<timeval>.size))
                        continuation.resume(returning: descriptor)
                    } catch {
                        LibC.close(descriptor)
                        throw error
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// A `TransferChannel` over an attached worker socket.
final class WorkerTransferChannel: TransferChannel, @unchecked Sendable {
    private let link: SocketTransferLink
    private let descriptor: Int32
    private let direction: FileTransferDirection

    init(descriptor: Int32, direction: FileTransferDirection) {
        self.descriptor = descriptor; self.direction = direction
        link = SocketTransferLink(descriptor: descriptor)
    }

    func send(_ frame: TransferFrame) async throws {
        if direction == .fromGuest {
            switch frame {
            // The agent paces itself by pipe backpressure: credit is a hint,
            // and it has exited by the time the client acknowledges the manifest.
            case .ack:
                try? await link.send(try TransferAgentCodec.encode(frame)); return
            case .manifestAck:
                return
            default: break
            }
        }
        try await link.send(try TransferAgentCodec.encode(frame))
    }

    func receive() async throws -> TransferFrame {
        try TransferAgentCodec.decode(try await link.receive())
    }

    /// Shuts the socket down; the descriptor is released only once no reader
    /// can still be blocked on it.
    func close() async { await link.close() }

    deinit { LibC.close(descriptor) }
}
