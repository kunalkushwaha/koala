import KoalaSystem
import Foundation
import KoalaAPI

public struct WorkerStreamAttachRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let runId: String
    public let executionId: String
    public let afterSequence: UInt64?
    public let wantsWrite: Bool
    public let nonce: String
    public let proof: String

    public init(
        runId: String, executionId: String, afterSequence: UInt64?,
        wantsWrite: Bool, nonce: String, proof: String
    ) {
        schemaVersion = 1; type = "stream-attach"; self.runId = runId
        self.executionId = executionId; self.afterSequence = afterSequence
        self.wantsWrite = wantsWrite; self.nonce = nonce; self.proof = proof
    }
}

public struct WorkerStreamAttachResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let runId: String
    public let workerInstanceId: String
    public let subscriberId: String
    public let executionId: String
    public let mode: ExecutionStreamMode
    public let writer: Bool
    public let nonce: String
    public let proof: String
    public let protocolVersion: WorkerProtocolVersion

    enum CodingKeys: String, CodingKey {
        case schemaVersion, type, runId, workerInstanceId, subscriberId
        case executionId, mode, writer, nonce, proof
        case protocolVersion = "protocol"
    }

    public init(
        runId: String, workerInstanceId: String,
        attachment: ExecutionStreamAttachment, nonce: String, proof: String
    ) {
        schemaVersion = 1; type = "stream-attached"; self.runId = runId
        self.workerInstanceId = workerInstanceId
        subscriberId = attachment.subscriberID
        executionId = attachment.executionID; mode = attachment.mode
        writer = attachment.writer; self.nonce = nonce; self.proof = proof
        protocolVersion = .init(major: 1, minor: 2)
    }
}

public actor WorkerStreamEndpoint {
    private let runID: String
    private let workerInstanceID: String
    private let authenticator: ReconnectAuthenticator
    private let hub: ExecutionStreamHub

    public init(
        runID: String, workerInstanceID: String,
        authenticator: ReconnectAuthenticator, hub: ExecutionStreamHub
    ) {
        self.runID = runID; self.workerInstanceID = workerInstanceID
        self.authenticator = authenticator; self.hub = hub
    }

    public func attach(_ data: Data) async throws
        -> (WorkerStreamAttachResponse, ExecutionStreamAttachment) {
        guard data.count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        let canonical: Data
        do {
            canonical = try StrictJSON.canonicalObject(
                data, allowedTopLevelKeys: [
                    "schemaVersion", "type", "runId", "executionId",
                    "afterSequence", "wantsWrite", "nonce", "proof",
                ])
        } catch { throw WorkerError.authenticationFailed }
        let request: WorkerStreamAttachRequest
        do {
            request = try JSONDecoder().decode(
                WorkerStreamAttachRequest.self, from: canonical)
        } catch { throw WorkerError.authenticationFailed }
        try authenticator.authenticateStreamAttach(request)
        let attachment = try await hub.attach(
            executionID: request.executionId, expectedRunID: runID,
            afterSequence: request.afterSequence, wantsWrite: request.wantsWrite)
        let proof = authenticator.streamAttachResponseProof(
            nonce: request.nonce, workerInstanceID: workerInstanceID,
            attachment: attachment)
        return (WorkerStreamAttachResponse(
            runId: runID, workerInstanceId: workerInstanceID,
            attachment: attachment, nonce: request.nonce, proof: proof), attachment)
    }
}

public enum WorkerStreamClientCommand: Equatable, Sendable {
    case poll
    case input(Data)
    case stdinEOF
    case resize(columns: UInt16, rows: UInt16)
    case signal(ExecutionStreamSignal)
    case detach
}

public enum WorkerStreamServerFrame: Equatable, Sendable {
    case output(ExecutionOutputFrame)
    case gap(from: UInt64, through: UInt64)
    case result(WorkerExecutionStatus)
    case acknowledgement(UInt8)
}

public enum WorkerStreamFrameCodec {
    private static let version: UInt8 = 1
    private static let maximumPayload = 64 << 10

    public static func decodeClient(_ data: Data) throws -> WorkerStreamClientCommand {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, bytes[0] == version else {
            throw WorkerError.authenticationFailed
        }
        switch bytes[1] {
        case 1:
            guard bytes.count == 2 else { throw WorkerError.authenticationFailed }
            return .poll
        case 2:
            guard bytes.count >= 4, bytes.count <= maximumPayload + 3,
                  bytes[2] == 0 else { throw WorkerError.authenticationFailed }
            return .input(Data(bytes.dropFirst(3)))
        case 3:
            guard bytes.count == 2 else { throw WorkerError.authenticationFailed }
            return .stdinEOF
        case 4:
            guard bytes.count == 6 else { throw WorkerError.authenticationFailed }
            return .resize(columns: readUInt16(bytes, at: 2), rows: readUInt16(bytes, at: 4))
        case 5:
            guard bytes.count == 3,
                  let signal = ExecutionStreamSignal(rawValue: bytes[2]) else {
                throw WorkerError.authenticationFailed
            }
            return .signal(signal)
        case 6:
            guard bytes.count == 2 else { throw WorkerError.authenticationFailed }
            return .detach
        default: throw WorkerError.authenticationFailed
        }
    }

    public static func encodeClient(_ command: WorkerStreamClientCommand) -> Data {
        switch command {
        case .poll: return Data([version, 1])
        case .input(let payload): return Data([version, 2, 0]) + payload
        case .stdinEOF: return Data([version, 3])
        case .resize(let columns, let rows):
            return Data([version, 4]) + encode(columns) + encode(rows)
        case .signal(let signal): return Data([version, 5, signal.rawValue])
        case .detach: return Data([version, 6])
        }
    }

    public static func encodeServer(_ frame: WorkerStreamServerFrame) throws -> Data {
        switch frame {
        case .output(let output):
            guard !output.bytes.isEmpty, output.bytes.count <= maximumPayload else {
                throw WorkerError.invalidPlan("stream output frame size")
            }
            return Data([version, 129]) + encode(output.sequence)
                + Data([output.channel.rawValue]) + output.bytes
        case .gap(let from, let through):
            guard from <= through else { throw WorkerError.invalidPlan("stream gap") }
            return Data([version, 130]) + encode(from) + encode(through)
        case .result(let result):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return Data([version, 131]) + (try encoder.encode(result))
        case .acknowledgement(let operation): return Data([version, 132, operation])
        }
    }

    public static func decodeServer(_ data: Data) throws -> WorkerStreamServerFrame {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, bytes[0] == version else {
            throw WorkerError.authenticationFailed
        }
        switch bytes[1] {
        case 129:
            // S02A2B2: the encoder's payload limit holds on decode too.
            guard bytes.count >= 12, bytes.count <= 11 + maximumPayload,
                  let channel = ExecutionStreamChannel(rawValue: bytes[10]) else {
                throw WorkerError.authenticationFailed
            }
            return .output(.init(
                sequence: readUInt64(bytes, at: 2), channel: channel,
                bytes: Data(bytes.dropFirst(11))))
        case 130:
            guard bytes.count == 18 else { throw WorkerError.authenticationFailed }
            let from = readUInt64(bytes, at: 2), through = readUInt64(bytes, at: 10)
            guard from <= through else { throw WorkerError.authenticationFailed }
            return .gap(from: from, through: through)
        case 131:
            guard bytes.count > 2 else { throw WorkerError.authenticationFailed }
            do {
                return .result(try JSONDecoder().decode(
                    WorkerExecutionStatus.self, from: Data(bytes.dropFirst(2))))
            } catch { throw WorkerError.authenticationFailed }
        case 132:
            guard bytes.count == 3 else { throw WorkerError.authenticationFailed }
            return .acknowledgement(bytes[2])
        default: throw WorkerError.authenticationFailed
        }
    }

    private static func encode(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    private static func encode(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64((7 - $0) * 8)) })
    }

    private static func readUInt16(_ bytes: [UInt8], at index: Int) -> UInt16 {
        (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
    }

    private static func readUInt64(_ bytes: [UInt8], at index: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { ($0 << 8) | UInt64(bytes[index + $1]) }
    }
}

public final class WorkerStreamServer: @unchecked Sendable {
    private let listener: Int32
    private let expectedUID: uid_t
    private let endpoint: WorkerStreamEndpoint
    private let transfers: WorkerTransferEndpoint?
    private let hub: ExecutionStreamHub
    private let lock = NSLock()
    private var activeSessions = 0
    private let maximumSessions: Int

    public init(
        inheritedListener: Int32, expectedUID: uid_t = geteuid(),
        endpoint: WorkerStreamEndpoint, hub: ExecutionStreamHub,
        transfers: WorkerTransferEndpoint? = nil, maximumSessions: Int = 64
    ) throws {
        guard inheritedListener >= 3, maximumSessions > 0 else {
            throw WorkerError.invalidBootstrap("stream listener")
        }
        var socketType: Int32 = 0
        var typeLength = socklen_t(MemoryLayout.size(ofValue: socketType))
        guard getsockopt(inheritedListener, SOL_SOCKET, SO_TYPE, &socketType, &typeLength) == 0,
              socketType == LibC.streamSocket else {
            throw WorkerError.invalidBootstrap("stream listener is not a stream socket")
        }
        self.listener = inheritedListener; self.expectedUID = expectedUID
        self.endpoint = endpoint; self.hub = hub; self.transfers = transfers
        self.maximumSessions = maximumSessions
    }

    public func serveOne() async throws {
        let connection = try await WorkerControlServer.acceptOwner(
            listener: listener, expectedUID: expectedUID)
        guard reserveSession() else {
            close(connection); throw ExecutionStreamFailure.subscriberLimit
        }
        Task.detached { [self] in
            defer { close(connection); releaseSession() }
            var subscriberID: String?
            defer {
                if let subscriberID { Task { await hub.detach(subscriberID: subscriberID) } }
            }
            do {
                let body = try await Self.readFrame(connection)
                if Self.isTransferAttach(body) {
                    guard let transfers else { return }
                    let request: WorkerTransferAttachRequest
                    let response: WorkerTransferAttachResponse
                    do {
                        (request, response) = try await transfers.attach(body)
                    } catch WorkerError.invalidPhase("transfer busy") {
                        // Refused only after authentication: a retry hint, not a claim.
                        try? await Self.writeFrame(
                            WorkerTransferEndpoint.busyHint, to: connection)
                        return
                    }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    do {
                        try await Self.writeFrame(try encoder.encode(response), to: connection)
                        try Self.clearTimeouts(connection)
                    } catch {
                        await transfers.release(request.transferId)
                        return
                    }
                    await transfers.relay(request, link: SocketTransferLink(descriptor: connection))
                    return
                }
                let (response, attachment) = try await endpoint.attach(body)
                subscriberID = attachment.subscriberID
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                try await Self.writeFrame(try encoder.encode(response), to: connection)
                try Self.clearTimeouts(connection)
                try await session(connection, subscriberID: attachment.subscriberID)
            } catch { return }
        }
    }

    private func session(_ connection: Int32, subscriberID: String) async throws {
        while true {
            let body = try await Self.readFrame(connection)
            switch try WorkerStreamFrameCodec.decodeClient(body) {
            case .poll:
                for event in try await hub.pull(subscriberID: subscriberID) {
                    let frame: WorkerStreamServerFrame = switch event {
                    case .output(let value): .output(value)
                    case .gap(let from, let through): .gap(from: from, through: through)
                    case .result(let value): .result(value)
                    }
                    try await Self.writeFrame(
                        try WorkerStreamFrameCodec.encodeServer(frame), to: connection)
                }
                try await Self.writeFrame(
                    try WorkerStreamFrameCodec.encodeServer(.acknowledgement(1)),
                    to: connection)
            case .input(let bytes):
                try await hub.writeInput(subscriberID: subscriberID, bytes: bytes)
                try await acknowledge(2, on: connection)
            case .stdinEOF:
                try await hub.closeStdin(subscriberID: subscriberID)
                try await acknowledge(3, on: connection)
            case .resize(let columns, let rows):
                try await hub.resize(
                    subscriberID: subscriberID, columns: columns, rows: rows)
                try await acknowledge(4, on: connection)
            case .signal(let signal):
                try await hub.signal(subscriberID: subscriberID, signal: signal)
                try await acknowledge(5, on: connection)
            case .detach: return
            }
        }
    }

    /// The first frame's `type` selects a transfer session; anything else is
    /// handled as an execution stream attach.
    private static func isTransferAttach(_ body: Data) -> Bool {
        struct Kind: Decodable { let type: String }
        return (try? JSONDecoder().decode(Kind.self, from: body))?.type == "transfer-attach"
    }

    private func acknowledge(_ operation: UInt8, on connection: Int32) async throws {
        try await Self.writeFrame(
            try WorkerStreamFrameCodec.encodeServer(.acknowledgement(operation)),
            to: connection)
    }

    private func reserveSession() -> Bool {
        lock.withLock {
            guard activeSessions < maximumSessions else { return false }
            activeSessions += 1; return true
        }
    }

    private func releaseSession() { lock.withLock { activeSessions -= 1 } }

    private static func clearTimeouts(_ descriptor: Int32) throws {
        var timeout = timeval(tv_sec: 0, tv_usec: 0)
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                         socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                         socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            throw WorkerError.backend("clear stream timeouts: errno \(errno)")
        }
    }

    private static func readFrame(_ descriptor: Int32) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do { continuation.resume(returning: try WorkerControlServer.readFrame(descriptor)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func writeFrame(_ data: Data, to descriptor: Int32) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try WorkerControlServer.writeFrame(data, to: descriptor)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
