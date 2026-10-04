import Darwin
import Foundation
import KoalaAPI
import KoalaCore
import KoalaWorker

/// Translates W04A1 frames to and from the guest agent's binary framing
/// (docs/tasks/W04A2A.md). Bodies exclude the agent's length prefix.
public enum TransferAgentCodec {
    static let kinds: [TransferEntryType: UInt8] = [.directory: 0, .regular: 1, .symlink: 2]

    public static func encode(_ frame: TransferFrame) throws -> Data {
        switch frame {
        case .entry(let entry):
            guard let kind = kinds[entry.type], (0...0o777).contains(entry.mode) else {
                throw TransferError.invalidEntry(entry.path)
            }
            let path = Data(entry.path.utf8), target = Data((entry.target ?? "").utf8)
            guard path.count <= 4096, target.count <= 4096 else {
                throw TransferError.invalidPath(entry.path)
            }
            var body = Data([1, kind]) + be32(UInt32(entry.mode)) + be64(UInt64(entry.size ?? 0))
            body += try entry.sha256.map(rawDigest) ?? Data(count: 32)
            body += be16(UInt16(path.count)) + path + be16(UInt16(target.count)) + target
            return body
        case .content(let transferOffset, let entryOffset, let bytes):
            guard (1...TransferFrame.maximumContentBytes).contains(bytes.count),
                  transferOffset >= 0, entryOffset >= 0 else {
                throw TransferError.invalidFrame("content")
            }
            return Data([2]) + be64(UInt64(transferOffset)) + be64(UInt64(entryOffset)) + bytes
        case .manifest(let digest, let entries, let bytes):
            return Data([3]) + (try rawDigest(digest)) + be64(UInt64(entries)) + be64(UInt64(bytes))
        case .query:
            return Data([4])
        case .error:
            return Data([5]) // the host's only error is a cancel
        case .ack(let bytes, let entries):
            return Data([0x81]) + be64(UInt64(bytes)) + be64(UInt64(entries))
        case .manifestAck(let digest):
            return Data([0x82]) + (try rawDigest(digest))
        }
    }

    public static func decode(_ body: Data) throws -> TransferFrame {
        let bytes = [UInt8](body)
        guard let type = bytes.first else { throw TransferError.invalidFrame("empty") }
        let rest = Array(bytes.dropFirst())
        switch type {
        case 1:
            guard rest.count >= 49 else { throw TransferError.invalidFrame("entry") }
            let kind = rest[0]
            let mode = Int(u32(rest, 1)), size = u64(rest, 5)
            let digest = Data(rest[13..<45])
            let pathLength = Int(u16(rest, 45))
            guard rest.count >= 49 + pathLength else { throw TransferError.invalidFrame("entry") }
            let targetLength = Int(u16(rest, 47 + pathLength))
            guard rest.count == 49 + pathLength + targetLength,
                  let path = String(bytes: rest[47..<47 + pathLength], encoding: .utf8),
                  let target = String(bytes: rest[(49 + pathLength)...], encoding: .utf8),
                  size <= UInt64(Int64.max) else {
                throw TransferError.invalidFrame("entry")
            }
            let zero = digest.allSatisfy { $0 == 0 }
            switch kind {
            case 0:
                guard size == 0, zero, target.isEmpty else { throw TransferError.invalidFrame("entry") }
                return .entry(TransferEntry(path: path, type: .directory, mode: mode))
            case 1:
                guard target.isEmpty else { throw TransferError.invalidFrame("entry") }
                return .entry(TransferEntry(path: path, type: .regular, mode: mode,
                                            size: Int64(size), sha256: hexDigest(digest)))
            case 2:
                guard size == 0, zero, !target.isEmpty else { throw TransferError.invalidFrame("entry") }
                return .entry(TransferEntry(path: path, type: .symlink, mode: mode, target: target))
            default:
                throw TransferError.invalidFrame("entry kind")
            }
        case 2:
            guard rest.count > 16, rest.count - 16 <= TransferFrame.maximumContentBytes,
                  u64(rest, 0) <= UInt64(Int64.max), u64(rest, 8) <= UInt64(Int64.max) else {
                throw TransferError.invalidFrame("content")
            }
            return .content(transferOffset: Int64(u64(rest, 0)), entryOffset: Int64(u64(rest, 8)),
                            bytes: Data(rest[16...]))
        case 3:
            guard rest.count == 48 else { throw TransferError.invalidFrame("manifest") }
            return .manifest(digest: hexDigest(Data(rest[0..<32])),
                             entries: Int64(clamping: u64(rest, 32)),
                             bytes: Int64(clamping: u64(rest, 40)))
        case 0x81:
            guard rest.count == 16 else { throw TransferError.invalidFrame("ack") }
            return .ack(bytes: Int64(clamping: u64(rest, 0)), entries: Int64(clamping: u64(rest, 8)))
        case 0x82:
            guard rest.count == 32 else { throw TransferError.invalidFrame("manifest ack") }
            return .manifestAck(digest: hexDigest(Data(rest)))
        case 0x83:
            guard (1...64).contains(rest.count),
                  rest.allSatisfy({ (65...90).contains($0) || $0 == 95 }) else {
                throw TransferError.invalidFrame("error")
            }
            return .error(code: String(decoding: rest, as: UTF8.self))
        default:
            throw TransferError.invalidFrame("type \(type)")
        }
    }

    static func rawDigest(_ value: String) throws -> Data {
        guard value.hasPrefix("sha256:"), value.utf8.count == 71 else {
            throw TransferError.invalidFrame("digest")
        }
        var data = Data()
        var index = value.index(value.startIndex, offsetBy: 7)
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16),
                  value[index..<next].allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw TransferError.invalidFrame("digest")
            }
            data.append(byte); index = next
        }
        return data
    }

    static func hexDigest(_ data: Data) -> String {
        "sha256:" + data.map { String(format: "%02x", $0) }.joined()
    }

    private static func be16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xff)]) }
    private static func be32(_ v: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) }) }
    private static func be64(_ v: UInt64) -> Data { Data((0..<8).map { UInt8(truncatingIfNeeded: v >> (56 - 8 * $0)) }) }
    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(b[i + $1]) }
    }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 << 8 | UInt64(b[i + $1]) }
    }
}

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
        let nonce = (UUID().uuidString + UUID().uuidString).lowercased()
            .replacingOccurrences(of: "-", with: "")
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
                        Darwin.close(descriptor)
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

    deinit { Darwin.close(descriptor) }
}
