import KoalaSystem
import Foundation
import KoalaAPI

public struct WorkerTransferAttachRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let runId: String
    public let transferId: String
    public let direction: String
    public let guestPath: String
    public let replacement: String
    public let maxEntries: Int64
    public let maxTotalBytes: Int64
    public let maxEntryBytes: Int64
    public let nonce: String
    public var proof: String

    public static let keys: Set<String> = [
        "schemaVersion", "type", "runId", "transferId", "direction", "guestPath",
        "replacement", "maxEntries", "maxTotalBytes", "maxEntryBytes", "nonce", "proof",
    ]

    public init(
        runId: String, transferId: String, direction: String, guestPath: String,
        replacement: String, maxEntries: Int64, maxTotalBytes: Int64, maxEntryBytes: Int64,
        nonce: String, proof: String = ""
    ) {
        schemaVersion = 1; type = "transfer-attach"; self.runId = runId
        self.transferId = transferId; self.direction = direction; self.guestPath = guestPath
        self.replacement = replacement; self.maxEntries = maxEntries
        self.maxTotalBytes = maxTotalBytes; self.maxEntryBytes = maxEntryBytes
        self.nonce = nonce; self.proof = proof
    }

    /// Field rules independent of authentication.
    func validateFields() -> Bool {
        guard UUID(uuidString: transferId)?.uuidString.lowercased() == transferId,
              ["to-guest", "from-guest", "reconcile"].contains(direction),
              ["fail-if-exists", "replace"].contains(replacement),
              maxEntries > 0, maxTotalBytes >= 0, maxEntryBytes >= 0,
              guestPath.hasPrefix("/"), guestPath != "/", !guestPath.hasSuffix("/"),
              guestPath.utf8.count <= 4096,
              !guestPath.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f || $0 == 0x5c })
        else { return false }
        return guestPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }
    }
}

public struct WorkerTransferAttachResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let runId: String
    public let workerInstanceId: String
    public let transferId: String
    public let nonce: String
    public let proof: String

    public static let keys: Set<String> = [
        "schemaVersion", "type", "runId", "workerInstanceId", "transferId", "nonce", "proof",
    ]

    public init(runId: String, workerInstanceId: String, transferId: String,
                nonce: String, proof: String) {
        schemaVersion = 1; type = "transfer-attached"; self.runId = runId
        self.workerInstanceId = workerInstanceId; self.transferId = transferId
        self.nonce = nonce; self.proof = proof
    }
}

/// One `koala-transfer` process inside the guest.
public protocol GuestTransferProcess: Sendable {
    /// Queues stdin bytes, waiting while the bounded queue is full.
    func write(_ data: Data) async throws
    func closeInput() async
    /// The next stdout chunk, or nil once the agent's output has ended.
    func read() async throws -> Data?
    func kill() async
    /// The agent's exit status once it has exited, or nil if unknown.
    func wait() async -> Int32?
}

public protocol GuestTransferBackend: Sendable {
    /// Starts the agent with these arguments; the backend supplies the binary path.
    func startTransferAgent(arguments: [String]) async throws -> any GuestTransferProcess
    /// Runs the agent to completion (used for `abort`) and returns its exit status.
    func runTransferAgent(arguments: [String]) async throws -> Int32
    /// The agent's commit record for a transfer, if one exists.
    func readTransferRecord(transferID: String) async throws -> Data?
}

/// Agent frame rules the worker enforces without interpreting content.
public enum TransferAgentFraming {
    public static let maximumFrameBytes = 70_000
    public static let toGuestHostTypes: Set<UInt8> = [1, 2, 3, 4, 5]
    public static let fromGuestHostTypes: Set<UInt8> = [0x81, 5]
    public static let toGuestAgentTypes: Set<UInt8> = [0x81, 0x82, 0x83]
    public static let fromGuestAgentTypes: Set<UInt8> = [1, 2, 3, 0x83]
    public static let manifestAck: UInt8 = 0x82
    public static let error: UInt8 = 0x83

    public static func errorFrame(_ code: String) -> Data {
        Data([error]) + Data(code.utf8)
    }

    /// Accumulates agent stdout and splits it into frame bodies.
    public struct Parser: Sendable {
        private var buffer = Data()
        private let allowed: Set<UInt8>

        public init(allowed: Set<UInt8>) { self.allowed = allowed }

        public mutating func append(_ data: Data) throws -> [Data] {
            buffer.append(data)
            var frames: [Data] = []
            while buffer.count >= 4 {
                let bytes = [UInt8](buffer.prefix(4))
                let length = Int(bytes[0]) << 24 | Int(bytes[1]) << 16
                    | Int(bytes[2]) << 8 | Int(bytes[3])
                guard (1...maximumFrameBytes).contains(length) else {
                    throw WorkerError.backend("transfer agent frame length")
                }
                guard buffer.count >= 4 + length else { break }
                let body = Data(buffer.dropFirst(4).prefix(length))
                guard allowed.contains(body[body.startIndex]) else {
                    throw WorkerError.backend("transfer agent frame type")
                }
                frames.append(body)
                buffer = Data(buffer.dropFirst(4 + length))
            }
            return frames
        }

        public var hasPartialFrame: Bool { !buffer.isEmpty }
    }

    static func prefixed(_ body: Data) -> Data {
        var data = Data(count: 4)
        let length = UInt32(body.count)
        data[0] = UInt8(length >> 24); data[1] = UInt8(truncatingIfNeeded: length >> 16)
        data[2] = UInt8(truncatingIfNeeded: length >> 8); data[3] = UInt8(truncatingIfNeeded: length)
        return data + body
    }

    /// Parses `v1 committed sha256:<64 hex>\n` into the 32-byte digest.
    public static func committedDigest(_ record: Data) -> Data? {
        let text = String(decoding: record, as: UTF8.self)
        let prefix = "v1 committed sha256:"
        guard text.hasPrefix(prefix), text.hasSuffix("\n"), text.utf8.count == prefix.count + 65
        else { return nil }
        let hex = Array(text.utf8.dropFirst(prefix.count).dropLast())
        var digest = Data()
        var index = 0
        while index < hex.count {
            guard let byte = UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self),
                                   radix: 16),
                  hex[index..<index + 2].allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
            digest.append(byte); index += 2
        }
        return digest
    }
}

/// Authenticates transfer attaches and relays frames between the manager
/// socket and the guest agent.
public actor WorkerTransferEndpoint {
    public static let maximumActiveTransfers = 4
    /// Sent instead of an attach response when an authenticated attach finds
    /// no free slot. Unauthenticated: clients treat it only as a retry hint.
    public static let busyHint = Data(
        #"{"code":"TRANSFER_BUSY","schemaVersion":1,"type":"transfer-rejected"}"#.utf8)
    public static let stateDirectory = "/var/lib/koala/transfers"

    private let runID: String
    private let workerInstanceID: String
    private let authenticator: ReconnectAuthenticator
    private let backend: any GuestTransferBackend
    private let exitGraceNanoseconds: UInt64
    private var active: Set<String> = []

    public init(
        runID: String, workerInstanceID: String, authenticator: ReconnectAuthenticator,
        backend: any GuestTransferBackend, exitGraceNanoseconds: UInt64 = 10_000_000_000
    ) {
        self.runID = runID; self.workerInstanceID = workerInstanceID
        self.authenticator = authenticator; self.backend = backend
        self.exitGraceNanoseconds = exitGraceNanoseconds
    }

    /// Validates and authenticates an attach, reserving the transfer ID.
    public func attach(_ data: Data) throws
        -> (WorkerTransferAttachRequest, WorkerTransferAttachResponse) {
        guard data.count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        let request: WorkerTransferAttachRequest
        do {
            let canonical = try StrictJSON.canonicalObject(
                data, allowedTopLevelKeys: WorkerTransferAttachRequest.keys)
            request = try JSONDecoder().decode(WorkerTransferAttachRequest.self, from: canonical)
        } catch { throw WorkerError.authenticationFailed }
        try authenticator.authenticateTransferAttach(request)
        guard request.validateFields() else { throw WorkerError.invalidPlan("transfer attach") }
        guard !active.contains(request.transferId),
              active.count < Self.maximumActiveTransfers else {
            throw WorkerError.invalidPhase("transfer busy")
        }
        active.insert(request.transferId)
        let proof = authenticator.transferAttachResponseProof(
            nonce: request.nonce, workerInstanceID: workerInstanceID,
            transferID: request.transferId)
        return (request, WorkerTransferAttachResponse(
            runId: runID, workerInstanceId: workerInstanceID,
            transferId: request.transferId, nonce: request.nonce, proof: proof))
    }

    public func release(_ transferID: String) { active.remove(transferID) }

    static func agentArguments(_ request: WorkerTransferAttachRequest) -> [String] {
        let limits = [request.maxEntries, request.maxTotalBytes, request.maxEntryBytes]
            .map(String.init)
        return request.direction == "to-guest"
            ? ["receive", request.guestPath, request.replacement, request.transferId]
                + limits + [stateDirectory]
            : ["send", request.guestPath, request.transferId] + limits
    }

    /// Settles a to-guest transfer whose agent is gone: `recover` records the
    /// commit iff the prepared tree is at the destination and removes staging.
    /// Returns the committed digest, or nil when nothing was published.
    func settle(_ request: WorkerTransferAttachRequest) async -> Data? {
        _ = try? await backend.runTransferAgent(
            arguments: ["recover", request.guestPath, request.transferId, Self.stateDirectory])
        guard let record = try? await backend.readTransferRecord(transferID: request.transferId)
        else { return nil }
        return TransferAgentFraming.committedDigest(record)
    }

    /// Runs one attached transfer over `link` until the agent and link end.
    public func relay(_ request: WorkerTransferAttachRequest, link: any TransferLink) async {
        defer { active.remove(request.transferId) }
        if request.direction == "reconcile" {
            // A restarted manager asks for the outcome of a transfer it was
            // committing. No agent runs; the reply is the settled outcome.
            if let digest = await settle(request) {
                try? await link.send(Data([TransferAgentFraming.manifestAck]) + digest)
            } else {
                try? await link.send(TransferAgentFraming.errorFrame("TRANSFER_UNCOMMITTED"))
            }
            await link.close()
            return
        }
        let toGuest = request.direction == "to-guest"
        let process: any GuestTransferProcess
        do {
            process = try await backend.startTransferAgent(
                arguments: Self.agentArguments(request))
        } catch {
            try? await link.send(TransferAgentFraming.errorFrame("TRANSFER_AGENT_LOST"))
            await link.close()
            return
        }
        let allowedIn = toGuest
            ? TransferAgentFraming.toGuestHostTypes : TransferAgentFraming.fromGuestHostTypes
        let grace = exitGraceNanoseconds
        // Manager → agent.
        let inbound = Task {
            while true {
                guard let body = try? await link.receive() else { break }
                guard (1...TransferAgentFraming.maximumFrameBytes).contains(body.count),
                      allowedIn.contains(body[body.startIndex]) else {
                    await process.kill(); return
                }
                do { try await process.write(TransferAgentFraming.prefixed(body)) }
                catch { return }
            }
            // The manager is gone: a receiving agent cleans its own staging on
            // EOF; a sending agent has nothing to clean and is stopped.
            if toGuest {
                await process.closeInput()
                try? await Task.sleep(nanoseconds: grace)
            }
            await process.kill()
        }
        // Agent → manager.
        var parser = TransferAgentFraming.Parser(allowed: toGuest
            ? TransferAgentFraming.toGuestAgentTypes : TransferAgentFraming.fromGuestAgentTypes)
        var terminal = false
        var malformed = false
        reading: while true {
            let chunk: Data?
            do { chunk = try await process.read() } catch { break }
            guard let chunk else { break }
            let frames: [Data]
            do { frames = try parser.append(chunk) } catch {
                malformed = true; await process.kill(); break reading
            }
            for frame in frames {
                let type = frame[frame.startIndex]
                if type == TransferAgentFraming.manifestAck || type == TransferAgentFraming.error {
                    terminal = true
                }
                try? await link.send(frame)
            }
        }
        _ = await process.wait()
        inbound.cancel()
        if !terminal || malformed {
            // A settled commit is reported even though the agent's
            // acknowledgement was lost; otherwise only staging is removed.
            if toGuest, let digest = await settle(request), !malformed {
                try? await link.send(Data([TransferAgentFraming.manifestAck]) + digest)
            } else {
                try? await link.send(TransferAgentFraming.errorFrame(
                    malformed ? "TRANSFER_AGENT_PROTOCOL" : "TRANSFER_AGENT_LOST"))
            }
        }
        await link.close()
    }
}

/// The manager side of an attached transfer, as frame bodies.
public protocol TransferLink: Sendable {
    func send(_ body: Data) async throws
    func receive() async throws -> Data
    func close() async
}

/// A `TransferLink` over an attached stream-socket connection.
public final class SocketTransferLink: TransferLink, @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()
    private var closed = false

    public init(descriptor: Int32) { self.descriptor = descriptor }

    public func send(_ body: Data) async throws {
        try await Self.blocking { [descriptor] in
            try WorkerControlServer.writeFrame(body, to: descriptor)
        }
    }

    public func receive() async throws -> Data {
        try await Self.blocking { [descriptor] in try WorkerControlServer.readFrame(descriptor) }
    }

    /// Shuts the connection down so a blocked read returns; the owner closes it.
    public func close() async {
        let first = lock.withLock { () -> Bool in
            defer { closed = true }
            return !closed
        }
        if first { _ = shutdown(descriptor, Int32(SHUT_RDWR)) }
    }

    private static func blocking<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}
