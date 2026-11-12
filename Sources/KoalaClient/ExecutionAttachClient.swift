import Crypto
import Foundation
import NIOCore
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
    /// The upgrade was refused with a normal API response. C49 (#452):
    /// `retryable` is the response's own; one without it is retryable.
    case refused(status: Int, code: String, message: String, retryable: Bool)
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
        guard !path.contains(where: { $0 == " " || $0 == "\r" || $0 == "\n" }) else {
            throw AttachError.protocolViolation("the attach path is not a request target")
        }
        let upgraded = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        var keyBytes = [UInt8](repeating: 0, count: 16)
        for index in keyBytes.indices { keyBytes[index] = UInt8.random(in: 0...255) }
        let key = Data(keyBytes).base64EncodedString()
        let handshake = WebSocketHandshake(key: key, promise: upgraded, handler: handler)
        let channel: Channel
        do {
            channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(self.configuration.connectTimeout)
                .channelInitializer { channel in channel.pipeline.addHandler(handshake) }
                .connect(unixDomainSocketPath: self.configuration.socket.path).get()
        } catch {
            // L08A: the upgrade promise is completed on every path (as
            // KoalaClient.send's, L07G5): a stale socket left it pending,
            // and NIO traps on a leaked promise in debug builds.
            let failure = AttachError.transport("cannot connect to the manager: \(error)")
            handshake.abandon(failure)
            throw failure
        }
        let request = "GET \(path) HTTP/1.1\r\nHost: koala\r\nConnection: upgrade\r\n" +
            "Upgrade: websocket\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        do {
            try await channel.writeAndFlush(channel.allocator.buffer(string: request)).get()
            try await upgraded.futureResult.get()
        } catch {
            try? await channel.close().get()
            throw error
        }
        return channel
    }
}

/// L08B: the client side of the WebSocket upgrade, on raw bytes. NIO's HTTP
/// client upgrade (2.103.0) dropped whatever followed the 101 in the same
/// read: the server's first frame was lost when the manager's "attached"
/// arrived with its 101, and `koala cp` waited for it forever. Here the bytes
/// after the response head go straight to the WebSocket decoder.
/// A non-101 answer is collected (its `Content-Length` body, or to EOF) as a
/// refusal. The promise is completed exactly once.
final class WebSocketHandshake: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    /// A response head or refusal body larger than this is a protocol error.
    static let maximumBytes = 64 << 10
    private let expectedAccept: String
    private let promise: EventLoopPromise<Void>
    private let handler: any ChannelHandler & Sendable
    private let lock = NSLock()
    private var completed = false
    private var received = Data()
    /// A refusal's status and body length, once its head has arrived.
    private var refusal: (status: Int, bodyStart: Int, length: Int?)?

    init(key: String, promise: EventLoopPromise<Void>, handler: any ChannelHandler & Sendable) {
        expectedAccept = Data(Insecure.SHA1.hash(
            data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        self.promise = promise; self.handler = handler
    }

    /// Completes the promise unless it already was; true for the first call.
    private func complete(_ error: AttachError?) -> Bool {
        let first = lock.withLock { () -> Bool in defer { completed = true }; return !completed }
        guard first else { return false }
        if let error { promise.fail(error) } else { promise.succeed(()) }
        return true
    }

    /// The connection never came up (L08A): fails the promise unless done.
    func abandon(_ error: AttachError) { _ = complete(error) }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        if refusal != nil { return finishRefusalIfComplete(context: context) }
        guard let end = received.range(of: Data("\r\n\r\n".utf8)) else {
            if received.count > Self.maximumBytes { fail(context, "oversized upgrade response") }
            return
        }
        let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), let status = Int(statusLine[1]) else {
            return fail(context, "malformed upgrade response")
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return fail(context, "malformed upgrade response") }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        guard status == 101 else {
            let length = headers["content-length"].flatMap(Int.init)
            refusal = (status, end.upperBound - received.startIndex, length)
            return finishRefusalIfComplete(context: context)
        }
        guard headers["upgrade"]?.lowercased() == "websocket",
              headers["connection"]?.lowercased().split(separator: ",")
                .contains(where: { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }) == true,
              headers["sec-websocket-accept"] == expectedAccept else {
            return fail(context, "the upgrade response is not a WebSocket acceptance")
        }
        let rest = received[end.upperBound...]
        received = Data()
        do {
            let pipeline = context.pipeline.syncOperations
            try pipeline.addHandler(WebSocketFrameEncoder(), position: .after(self))
            let decoder = ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: 1 << 20))
            try pipeline.addHandler(decoder, position: .after(self))
            try pipeline.addHandler(handler, position: .last)
        } catch {
            return fail(context, "cannot install the WebSocket handlers: \(error)")
        }
        guard complete(nil) else { return }
        // Bytes that came with the 101 are the server's first frames.
        if !rest.isEmpty {
            context.fireChannelRead(wrapInboundOut(context.channel.allocator.buffer(bytes: rest)))
            context.fireChannelReadComplete()
        }
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }

    private func finishRefusalIfComplete(context: ChannelHandlerContext, atEOF: Bool = false) {
        guard let refusal else { return }
        let body = received.dropFirst(refusal.bodyStart)
        if let length = refusal.length, body.count < length, !atEOF {
            if body.count > Self.maximumBytes { fail(context, "oversized refusal") }
            return
        }
        if refusal.length == nil, !atEOF {
            if body.count > Self.maximumBytes { fail(context, "oversized refusal") }
            return
        }
        let object = (try? JSONSerialization.jsonObject(with: Data(body.prefix(refusal.length ?? body.count))))
            as? [String: Any]
        let error = object?["error"] as? [String: Any] ?? object ?? [:]
        _ = complete(.refused(
            status: refusal.status, code: error["code"] as? String ?? "UNKNOWN",
            message: error["message"] as? String ?? "the attach request was refused",
            retryable: error["retryable"] as? Bool ?? true))
        context.close(promise: nil)
    }

    private func fail(_ context: ChannelHandlerContext, _ reason: String) {
        _ = complete(.transport(reason))
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(context, "\(error)")
    }

    func channelInactive(context: ChannelHandlerContext) {
        if refusal != nil { finishRefusalIfComplete(context: context, atEOF: true) }
        _ = complete(.transport("connection closed before the upgrade completed"))
        context.fireChannelInactive()
    }

    /// Removed with no outcome (the channel torn down): the waiter is told.
    func handlerRemoved(context: ChannelHandlerContext) {
        _ = complete(.transport("connection closed before the upgrade completed"))
    }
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
