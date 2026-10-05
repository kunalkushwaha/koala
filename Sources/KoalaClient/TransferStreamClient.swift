import Foundation
import NIOCore
import NIOPosix
import NIOWebSocket

// W09A2B: the file-transfer stream client. One masked RFC 6455 connection to
// `GET /v1/file-transfers/{id}/stream` (docs/contracts/file-transfer-websocket.md).
// Messages pass through raw: the caller decodes transfer frames, so this
// module stays independent of the transfer codec.

public enum TransferStreamMessage: Sendable, Equatable {
    case text(Data)
    case binary(Data)
    case closed(code: UInt16?)
}

public final class TransferStream: @unchecked Sendable {
    /// A content frame is two 64-bit offsets and at most 64 KiB of bytes.
    public static let maximumBinaryBytes = 16 + (64 << 10)
    private let channel: Channel
    private var iterator: AsyncThrowingStream<TransferStreamMessage, Error>.AsyncIterator

    init(channel: Channel, messages: AsyncThrowingStream<TransferStreamMessage, Error>) {
        self.channel = channel; iterator = messages.makeAsyncIterator()
    }

    /// The next message; `.closed` once the connection has ended. One reader
    /// at a time.
    public func receive() async throws -> TransferStreamMessage {
        try await iterator.next() ?? .closed(code: nil)
    }

    /// Sends one text frame and waits until it is written, so a slow server
    /// slows the sender.
    public func sendText(_ data: Data) async throws {
        try await send(.text, data)
    }

    public func sendBinary(_ data: Data) async throws {
        guard data.count <= Self.maximumBinaryBytes else {
            throw AttachError.protocolViolation("binary frame larger than the transfer limit")
        }
        try await send(.binary, data)
    }

    public func close() async {
        var buffer = channel.allocator.buffer(capacity: 2)
        buffer.writeInteger(UInt16(1000))
        _ = try? await channel.writeAndFlush(Self.frame(.connectionClose, buffer)).get()
        try? await channel.close().get()
    }

    private func send(_ opcode: WebSocketOpcode, _ data: Data) async throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        do {
            try await channel.writeAndFlush(Self.frame(opcode, buffer)).get()
        } catch {
            throw AttachError.transport("\(error)")
        }
    }

    private static func frame(_ opcode: WebSocketOpcode, _ data: ByteBuffer) -> WebSocketFrame {
        WebSocketFrame(fin: true, opcode: opcode, maskKey: WebSocketMaskingKey.random(), data: data)
    }
}

extension KoalaClient {
    /// Opens a transfer's stream. Refusals arrive as `AttachError.refused`
    /// (for example 429 `TRANSFER_BUSY` or 409 `TRANSFER_ATTACHED`).
    public func openTransferStream(transferID: String, runID: String) async throws -> TransferStream {
        let path = "/v1/file-transfers/\(Self.segment(transferID))/stream?runId=\(Self.query(runID))"
        let (messages, continuation) = AsyncThrowingStream.makeStream(of: TransferStreamMessage.self)
        let handler = TransferStreamHandler(continuation: continuation)
        let channel = try await openWebSocket(path: path, handler: handler)
        channel.closeFuture.whenComplete { _ in handler.finish() }
        return TransferStream(channel: channel, messages: messages)
    }
}

/// Passes data frames through; control frames are handled here.
private final class TransferStreamHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    private let continuation: AsyncThrowingStream<TransferStreamMessage, Error>.Continuation
    private var finished = false

    init(continuation: AsyncThrowingStream<TransferStreamMessage, Error>.Continuation) {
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
        case .text:
            guard payload.readableBytes <= 256 << 10, let bytes = payload.readBytes(length: payload.readableBytes) else {
                return fail(context, "server text frame")
            }
            continuation.yield(.text(Data(bytes)))
        case .binary:
            guard payload.readableBytes <= TransferStream.maximumBinaryBytes,
                  let bytes = payload.readBytes(length: payload.readableBytes) else {
                return fail(context, "server binary frame")
            }
            continuation.yield(.binary(Data(bytes)))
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
