// L06G2: an HTTP CONNECT proxy on 127.0.0.1 for the Linux HTTP clients'
// proxy tests: records each tunnel's target and Proxy-Authorization, can
// require credentials or refuse, and otherwise splices the two connections.
// Test support only.
#if !canImport(Darwin)
import Foundation
import NIOCore
import NIOPosix

public final class TestConnectProxy: @unchecked Sendable {
    public struct Tunnel: Equatable, Sendable {
        public let target: String
        public let authorization: String?
        public init(target: String, authorization: String?) { self.target = target; self.authorization = authorization }
    }

    public let port: Int
    private let channel: any Channel
    private let lock = NSLock()
    private var seen: [Tunnel] = []
    /// When set, a tunnel without exactly this Proxy-Authorization gets 407.
    public let requiredAuthorization: String?
    /// When set, every tunnel is refused with this status.
    public let refuseWith: Int?

    public var tunnels: [Tunnel] { lock.withLock { seen } }
    public var url: String { "http://127.0.0.1:\(port)" }

    public init(requiredAuthorization: String? = nil, refuseWith: Int? = nil) throws {
        self.requiredAuthorization = requiredAuthorization
        self.refuseWith = refuseWith
        let box = ProxyBox()
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(ConnectHandler(box: box)) }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        port = channel.localAddress?.port ?? 0
        box.proxy = self
    }

    public func close() { try? channel.close().wait() }

    fileprivate func record(_ tunnel: Tunnel) { lock.withLock { seen.append(tunnel) } }
}

private final class ProxyBox: @unchecked Sendable { weak var proxy: TestConnectProxy? }

/// Reads the CONNECT head, then glues the client to the target.
private final class ConnectHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let box: ProxyBox
    private var head = ByteBuffer()
    private var connecting = false
    private var pending: [ByteBuffer] = []

    init(box: ProxyBox) { self.box = box }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        if connecting { pending.append(bytes); return }
        head.writeBuffer(&bytes)
        let text = String(decoding: head.readableBytesView, as: UTF8.self)
        guard let end = text.range(of: "\r\n\r\n"), let proxy = box.proxy else { return }
        connecting = true
        let lines = text[..<end.lowerBound].split(separator: "\r\n")
        let request = lines.first?.split(separator: " ") ?? []
        let authorization = lines.dropFirst().first { $0.lowercased().hasPrefix("proxy-authorization:") }
            .map { String($0.dropFirst("proxy-authorization:".count)).trimmingCharacters(in: .whitespaces) }
        guard request.count == 3, request[0] == "CONNECT" else { reply(context, 405); return }
        let target = String(request[1])
        proxy.record(.init(target: target, authorization: authorization))
        if let status = proxy.refuseWith { reply(context, status); return }
        if let required = proxy.requiredAuthorization, authorization != required { reply(context, 407); return }
        guard let colon = target.lastIndex(of: ":"), let port = Int(target[target.index(after: colon)...]) else {
            reply(context, 400); return
        }
        let host = String(target[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let rest = String(text[end.upperBound...])
        if !rest.isEmpty { pending.append(ByteBuffer(string: rest)) }
        let client = context.channel
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        ClientBootstrap(group: context.eventLoop).connect(host: host, port: port).whenComplete { result in
            let context = bound.value
            guard case .success(let upstream) = result else { self.reply(context, 502); return }
            let (near, far) = Glue.pair()
            context.writeAndFlush(self.wrapOutboundOut(ByteBuffer(string: "HTTP/1.1 200 Connection Established\r\n\r\n")))
                .whenComplete { _ in
                    let context = bound.value
                    do {
                        try upstream.pipeline.syncOperations.addHandler(far)
                        try context.pipeline.syncOperations.addHandler(near, position: .after(self))
                        let held = self.pending; self.pending = []
                        for buffer in held { upstream.writeAndFlush(buffer, promise: nil) }
                        context.pipeline.syncOperations.removeHandler(self).whenComplete { _ in }
                    } catch { client.close(promise: nil); upstream.close(promise: nil) }
                }
        }
    }

    private func reply(_ context: ChannelHandlerContext, _ status: Int) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\n\r\n")))
            .whenComplete { _ in context.close(promise: nil) }
    }
}

/// Two handlers that forward each side's bytes to the other and close both
/// together.
private final class Glue: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var partner: Glue?
    private var context: ChannelHandlerContext?

    static func pair() -> (Glue, Glue) {
        let first = Glue(), second = Glue()
        first.partner = second; second.partner = first
        return (first, second)
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil; partner = nil }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.forward(unwrapInboundIn(data))
    }

    func channelInactive(context: ChannelHandlerContext) { partner?.closeOther() }

    private func forward(_ buffer: ByteBuffer) {
        guard let context else { return }
        let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.execute { loopBound.value.writeAndFlush(NIOAny(buffer), promise: nil) }
    }

    private func closeOther() {
        guard let context else { return }
        let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.execute { loopBound.value.close(promise: nil) }
    }
}
#endif
