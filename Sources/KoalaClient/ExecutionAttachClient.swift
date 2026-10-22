import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

// W09A1: the execution attach client. One masked RFC 6455 connection over the
// owner-verified Unix socket to `GET /v1/executions/{id}/attach`. Frames follow
// docs/contracts/execution-stream-websocket.md: client binary frames carry a
// stdin channel byte and at most 64 KiB; server binary frames carry a channel
// byte, a 64-bit sequence and bytes; text frames are small JSON objects.

public enum AttachEvent: Sendable, Equatable {
    case attached(mode: String, write: Bool)
    /// `channel` is 1 (stdout), 2 (stderr) or 3 (PTY).
    case output(channel: UInt8, sequence: UInt64, bytes: Data)
    case gap(from: UInt64, through: UInt64)
    /// The durable-compatible result object, as canonical JSON.
    case result(Data)
    /// An in-band error object, as JSON.
    case error(Data)
    case closed(code: UInt16?)
}

public enum AttachControl: Sendable, Equatable {
    case stdinEOF
    case resize(columns: Int, rows: Int)
    case signal(String)
    case detach

    var json: String {
        switch self {
        case .stdinEOF: #"{"type":"stdin_eof"}"#
        case .resize(let columns, let rows): #"{"type":"resize","columns":\#(columns),"rows":\#(rows)}"#
        case .signal(let name): #"{"type":"signal","signal":"\#(name)"}"#
        case .detach: #"{"type":"detach"}"#
        }
    }
}

public enum AttachError: Error, Equatable, Sendable {
    /// The upgrade was refused with a normal API response.
    case refused(status: Int, code: String, message: String)
    case protocolViolation(String)
    case transport(String)
}

/// A live attachment. Events arrive on `events`; input is sent with the
/// `send` methods. Closing releases the worker reservation without EOF,
/// signal or cancel (the contract's detach semantics apply to `detach`).
public final class ExecutionAttachment: @unchecked Sendable {
    public static let maximumStdinFrameBytes = 64 << 10
    public let events: AsyncThrowingStream<AttachEvent, Error>
    private let channel: Channel

    init(channel: Channel, events: AsyncThrowingStream<AttachEvent, Error>) {
        self.channel = channel; self.events = events
    }

    /// Sends host stdin bytes in frames of at most 64 KiB. Blocking; for a
    /// dedicated reader thread, never the event loop.
    public func sendStdin(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let end = min(offset + Self.maximumStdinFrameBytes, data.count)
            var buffer = channel.allocator.buffer(capacity: 1 + end - offset)
            buffer.writeInteger(UInt8(0))
            buffer.writeBytes(data[offset..<end])
            try channel.writeAndFlush(Self.frame(.binary, buffer)).wait()
            offset = end
        }
    }

    public func send(_ control: AttachControl) async throws {
        var buffer = channel.allocator.buffer(capacity: 64)
        buffer.writeString(control.json)
        try await channel.writeAndFlush(Self.frame(.text, buffer)).get()
    }

    public func sendBlocking(_ control: AttachControl) throws {
        var buffer = channel.allocator.buffer(capacity: 64)
        buffer.writeString(control.json)
        try channel.writeAndFlush(Self.frame(.text, buffer)).wait()
    }

    public func close() async {
        var buffer = channel.allocator.buffer(capacity: 2)
        buffer.writeInteger(UInt16(1000))
        _ = try? await channel.writeAndFlush(Self.frame(.connectionClose, buffer)).get()
        try? await channel.close().get()
    }

    private static func frame(_ opcode: WebSocketOpcode, _ data: ByteBuffer) -> WebSocketFrame {
        WebSocketFrame(fin: true, opcode: opcode, maskKey: WebSocketMaskingKey.random(), data: data)
    }
}

extension WebSocketMaskingKey {
    static func random() -> WebSocketMaskingKey {
        WebSocketMaskingKey([UInt8.random(in: 0...255), UInt8.random(in: 0...255),
                             UInt8.random(in: 0...255), UInt8.random(in: 0...255)])!
    }
}

extension KoalaClient {
    /// Attaches to an execution's stream. `cursor` is the last output
    /// sequence already received (reconnect); missing output is reported as
    /// a `gap` event.
    public func attach(executionID: String, runID: String, write: Bool, cursor: UInt64? = nil)
        async throws -> ExecutionAttachment {
        var query = "runId=\(Self.query(runID))&write=\(write ? "true" : "false")"
        if let cursor { query += "&cursor=\(cursor)" }
        let path = "/v1/executions/\(Self.segment(executionID))/attach?\(query)"
        let (events, continuation) = AsyncThrowingStream.makeStream(of: AttachEvent.self)
        let frames = AttachFrameHandler(continuation: continuation)
        let channel = try await openWebSocket(path: path, handler: frames)
        channel.closeFuture.whenComplete { _ in frames.finish() }
        return ExecutionAttachment(channel: channel, events: events)
    }

    /// Upgrades `path` on the manager socket to a WebSocket whose frames go
    /// to `handler`. A non-101 answer is `AttachError.refused` with the API
    /// envelope's code.
    func openWebSocket<Handler: ChannelHandler & Sendable>(path: String, handler: Handler)
        async throws -> Channel {
        try Self.verifySocket(configuration.socket)
        let upgraded = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        let refusal = RefusalCollector(promise: upgraded)
        var keyBytes = [UInt8](repeating: 0, count: 16)
        for index in keyBytes.indices { keyBytes[index] = UInt8.random(in: 0...255) }
        let upgrader = NIOWebSocketClientUpgrader(
            requestKey: Data(keyBytes).base64EncodedString(), maxFrameSize: 1 << 20,
            automaticErrorHandling: false
        ) { channel, _ in
            channel.pipeline.addHandler(handler).map { upgraded.succeed(()) }
        }
        let configuration = NIOHTTPClientUpgradeConfiguration(upgraders: [upgrader]) { channel in
            _ = channel.pipeline.removeHandler(refusal)
        }
        let channel: Channel
        do {
            channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(self.configuration.connectTimeout)
                .channelInitializer { channel in
                    channel.pipeline.addHTTPClientHandlers(withClientUpgrade: configuration).flatMap {
                        channel.pipeline.addHandler(refusal)
                    }
                }
                .connect(unixDomainSocketPath: self.configuration.socket.path).get()
        } catch {
            // L08A: the upgrade promise is completed on every path (as
            // KoalaClient.send's, L07G5): a stale socket left it pending,
            // and NIO traps on a leaked promise in debug builds.
            let failure = AttachError.transport("cannot connect to the manager: \(error)")
            refusal.abandon(failure)
            throw failure
        }
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
        head.headers.add(name: "Host", value: "koala")
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        do {
            try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            try await upgraded.futureResult.get()
        } catch {
            try? await channel.close().get()
            throw error
        }
        return channel
    }
}

/// Captures a non-101 response to the upgrade request as a refusal.
private final class RefusalCollector: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    private let promise: EventLoopPromise<Void>
    private var status = 0
    private var body = Data()
    private var completed = false
    /// L08A: whether this handler completed the promise (the upgrader
    /// completes it on success; removal only silences this handler).
    private var failedPromise = false

    init(promise: EventLoopPromise<Void>) { self.promise = promise }

    private func fail(_ error: AttachError) {
        guard !completed else { return }
        completed = true
        failedPromise = true
        promise.fail(error)
    }

    /// L08A: the connection never came up: the upgrader cannot have run, so
    /// the promise is failed here unless this handler already failed it
    /// (its removal, on a failed connect, silenced it without completing).
    func abandon(_ error: AttachError) {
        guard !failedPromise else { return }
        completed = true
        failedPromise = true
        promise.fail(error)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): status = Int(head.status.code)
        case .body(var buffer):
            if body.count < 64 << 10 { body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? []) }
        case .end:
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let error = object?["error"] as? [String: Any] ?? object ?? [:]
            fail(.refused(
                status: status, code: error["code"] as? String ?? "UNKNOWN",
                message: error["message"] as? String ?? "the attach request was refused"))
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(.transport("\(error)"))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(.transport("connection closed before the upgrade completed"))
    }

    /// The upgrade succeeded: this handler is removed and must stay silent.
    func handlerRemoved(context: ChannelHandlerContext) { completed = true }
}

/// Decodes server frames into events; anything outside the contract ends
/// the attachment with a protocol violation.
private final class AttachFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    private let continuation: AsyncThrowingStream<AttachEvent, Error>.Continuation
    private var finished = false

    init(continuation: AsyncThrowingStream<AttachEvent, Error>.Continuation) {
        self.continuation = continuation
    }

    func finish() {
        guard !finished else { return }
        finished = true
        continuation.finish()
    }

    private func fail(_ context: ChannelHandlerContext, _ reason: String) {
        guard !finished else { return }
        finished = true
        continuation.finish(throwing: AttachError.protocolViolation(reason))
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.fin, !frame.rsv1, !frame.rsv2, !frame.rsv3 else { return fail(context, "fragmented or extended frame") }
        var payload = frame.unmaskedData
        switch frame.opcode {
        case .binary:
            guard payload.readableBytes > 9, payload.readableBytes <= 9 + (64 << 10),
                  let channel = payload.readInteger(as: UInt8.self), (1...3).contains(channel),
                  let sequence = payload.readInteger(as: UInt64.self), sequence > 0,
                  let bytes = payload.readBytes(length: payload.readableBytes) else {
                return fail(context, "server binary frame")
            }
            continuation.yield(.output(channel: channel, sequence: sequence, bytes: Data(bytes)))
        case .text:
            guard payload.readableBytes <= 256 << 10,
                  let bytes = payload.readBytes(length: payload.readableBytes),
                  let object = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
                  let type = object["type"] as? String else { return fail(context, "server text frame") }
            switch type {
            case "attached":
                guard let mode = object["mode"] as? String, let write = object["write"] as? Bool else {
                    return fail(context, "attached frame")
                }
                continuation.yield(.attached(mode: mode, write: write))
            case "gap":
                guard let from = (object["from"] as? NSNumber)?.uint64Value,
                      let through = (object["through"] as? NSNumber)?.uint64Value else {
                    return fail(context, "gap frame")
                }
                continuation.yield(.gap(from: from, through: through))
            case "execution_result":
                guard let result = object["result"], JSONSerialization.isValidJSONObject(result),
                      let encoded = try? JSONSerialization.data(
                        withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]) else {
                    return fail(context, "result frame")
                }
                continuation.yield(.result(encoded))
            case "error":
                continuation.yield(.error(Data(bytes)))
            default:
                return fail(context, "unknown text frame \(type)")
            }
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: WebSocketMaskingKey.random(),
                                      data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .pong:
            break
        case .connectionClose:
            let code = payload.readableBytes >= 2 ? payload.readInteger(as: UInt16.self) : nil
            continuation.yield(.closed(code: code))
            finish()
            context.close(promise: nil)
        default:
            return fail(context, "unsupported opcode")
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        guard !finished else { return }
        finished = true
        continuation.finish(throwing: AttachError.transport("\(error)"))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) { finish() }
}
