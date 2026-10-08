import Darwin
import Foundation
import KoalaAPI
import KoalaWorker

public protocol WorkerStreamConnecting: Sendable {
    func connect(
        _ handle: ManagedWorkerHandle, executionID: String,
        afterSequence: UInt64?, wantsWrite: Bool
    ) async throws -> any LocalWebSocketSession
}

public struct UnixWorkerStreamClient: WorkerStreamConnecting, Sendable {
    public init() {}

    public func connect(
        _ handle: ManagedWorkerHandle, executionID: String,
        afterSequence: UInt64?, wantsWrite: Bool
    ) async throws -> any LocalWebSocketSession {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let descriptor = try WorkerControlServer.connect(
                        to: handle.streamSocket)
                    do {
                        let authenticator = try ReconnectAuthenticator(
                            secret: handle.reconnectSecret, runID: handle.runID)
                        let nonce = ReconnectAuthenticator.makeNonce()
                        let request = WorkerStreamAttachRequest(
                            runId: handle.runID, executionId: executionID,
                            afterSequence: afterSequence, wantsWrite: wantsWrite,
                            nonce: nonce,
                            proof: authenticator.streamAttachProof(
                                executionID: executionID,
                                afterSequence: afterSequence,
                                wantsWrite: wantsWrite, nonce: nonce))
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                        let responseData = try WorkerControlServer.exchange(
                            try encoder.encode(request), on: descriptor)
                        let canonical = try StrictJSON.canonicalObject(
                            responseData, allowedTopLevelKeys: [
                                "schemaVersion", "type", "runId", "workerInstanceId",
                                "subscriberId", "executionId", "mode", "writer",
                                "nonce", "proof", "protocol",
                            ])
                        let response = try JSONDecoder().decode(
                            WorkerStreamAttachResponse.self, from: canonical)
                        guard try encoder.encode(response) == canonical,
                              response.workerInstanceId == handle.workerInstanceID,
                              response.executionId == executionID,
                              response.writer == wantsWrite,
                              authenticator.verifyStreamAttachResponse(
                                response, nonce: nonce) else {
                            throw ManagerError.control(
                                "stream response authentication")
                        }
                        continuation.resume(returning: UnixWorkerStreamSession(
                            descriptor: descriptor, response: response))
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

// Internal, not private, so S02A1's fuzz target can reach decodeControl.
final class UnixWorkerStreamSession: LocalWebSocketSession, @unchecked Sendable {
    /// S02A2B2: one command's reply. A worker pulls at most 256 events and
    /// 4 MiB per poll; more is a protocol violation, not output to buffer.
    static let maximumFramesPerCommand = 1_024
    static let maximumBytesPerCommand = 8 << 20
    private let queue = DispatchQueue(label: "dev.koala.worker-stream-client")
    private var descriptor: Int32
    private let response: WorkerStreamAttachResponse

    init(descriptor: Int32, response: WorkerStreamAttachResponse) {
        self.descriptor = descriptor
        self.response = response
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func attached() async throws -> LocalWebSocketOutbound {
        try text([
            "type": "attached",
            "executionId": response.executionId,
            "mode": response.mode.rawValue,
            "write": response.writer,
        ])
    }

    func receive(
        _ message: LocalWebSocketInbound
    ) async throws -> [LocalWebSocketOutbound] {
        switch message {
        case .binary(let data):
            guard data.count > 1, data.first == 0 else {
                throw ManagerError.control("invalid stdin frame")
            }
            return try await command(.input(data.dropFirstData()))
        case .text(let data):
            return try await command(try Self.decodeControl(data))
        }
    }

    func poll() async throws -> [LocalWebSocketOutbound] {
        try await command(.poll)
    }

    func detach() async {
        _ = try? await command(.detach)
        queue.sync {
            if descriptor >= 0 {
                Darwin.close(descriptor)
                descriptor = -1
            }
        }
    }

    private func command(
        _ command: WorkerStreamClientCommand
    ) async throws -> [LocalWebSocketOutbound] {
        let expectedAcknowledgement = Self.acknowledgement(for: command)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    guard descriptor >= 0 else {
                        throw ManagerError.control("stream is detached")
                    }
                    try WorkerControlServer.writeFrame(
                        WorkerStreamFrameCodec.encodeClient(command),
                        to: descriptor)
                    if command == .detach {
                        continuation.resume(returning: [])
                        return
                    }
                    var outputs: [LocalWebSocketOutbound] = []
                    var replyBytes = 0, replyFrames = 0
                    while true {
                        let frame = try WorkerControlServer.readFrame(descriptor)
                        replyBytes += frame.count; replyFrames += 1
                        // The outputs, plus the acknowledgement that ends them.
                        guard replyFrames <= Self.maximumFramesPerCommand + 1 else {
                            throw ManagerError.control("stream reply exceeds \(Self.maximumFramesPerCommand) frames")
                        }
                        guard replyBytes <= Self.maximumBytesPerCommand else {
                            throw ManagerError.control("stream reply exceeds \(Self.maximumBytesPerCommand) bytes")
                        }
                        let decoded = try WorkerStreamFrameCodec.decodeServer(frame)
                        switch decoded {
                        case .acknowledgement(let operation):
                            guard operation == expectedAcknowledgement else {
                                throw ManagerError.control(
                                    "stream acknowledgement mismatch")
                            }
                            continuation.resume(returning: outputs)
                            return
                        case .output(let frame):
                            outputs.append(.binary(
                                Data([frame.channel.rawValue])
                                    + Self.encode(frame.sequence) + frame.bytes))
                        case .gap(let from, let through):
                            outputs.append(try text([
                                "type": "gap", "from": from, "through": through,
                            ]))
                        case .result(let result):
                            let encoded = try JSONEncoder().encode(result)
                            let object = try JSONSerialization.jsonObject(with: encoded)
                            outputs.append(try text([
                                "type": "execution_result", "result": object,
                            ]))
                        }
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func text(_ object: [String: Any]) throws -> LocalWebSocketOutbound {
        .text(try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
    }

    static func decodeControl(_ data: Data) throws -> WorkerStreamClientCommand {
        let canonical = try StrictJSON.canonicalObject(
            data, allowedTopLevelKeys: ["type", "columns", "rows", "signal"])
        guard let object = try JSONSerialization.jsonObject(with: canonical)
                as? [String: Any],
              let type = object["type"] as? String else {
            throw ManagerError.control("invalid stream control")
        }
        switch type {
        case "stdin_eof":
            guard object.count == 1 else { throw ManagerError.control("invalid stdin_eof") }
            return .stdinEOF
        case "detach":
            guard object.count == 1 else { throw ManagerError.control("invalid detach") }
            return .detach
        case "resize":
            guard object.count == 3,
                  let columns = (object["columns"] as? NSNumber)?.intValue,
                  let rows = (object["rows"] as? NSNumber)?.intValue,
                  (1...4096).contains(columns), (1...4096).contains(rows) else {
                throw ManagerError.control("invalid resize")
            }
            return .resize(columns: UInt16(columns), rows: UInt16(rows))
        case "signal":
            guard object.count == 2, let raw = object["signal"] as? String else {
                throw ManagerError.control("invalid signal")
            }
            let signal: ExecutionStreamSignal = switch raw {
            case "interrupt": .interrupt
            case "terminate": .terminate
            case "hangup": .hangup
            case "quit": .quit
            default: throw ManagerError.control("invalid signal")
            }
            return .signal(signal)
        default:
            throw ManagerError.control("unknown stream control")
        }
    }

    private static func encode(_ value: UInt64) -> Data {
        Data((0..<8).map {
            UInt8(truncatingIfNeeded: value >> UInt64((7 - $0) * 8))
        })
    }

    private static func acknowledgement(
        for command: WorkerStreamClientCommand
    ) -> UInt8? {
        switch command {
        case .poll: 1
        case .input: 2
        case .stdinEOF: 3
        case .resize: 4
        case .signal: 5
        case .detach: nil
        }
    }
}

private extension Data {
    func dropFirstData() -> Data { Data(dropFirst()) }
}
