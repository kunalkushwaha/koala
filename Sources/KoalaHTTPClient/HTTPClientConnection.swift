#if !canImport(Darwin)
import Foundation
import NIOCore
import NIOPosix

/// L06G2: one client connection for Koala's Linux HTTP clients: straight to
/// `host:port`, or through an HTTPS proxy's `CONNECT` tunnel. Once connected
/// (and tunnelled), `configure` runs on the channel's event loop to add the
/// TLS and HTTP handlers; its result is the future's.
public enum HTTPClientConnection {
    public enum Failure: Error, Equatable, Sendable {
        /// The proxy answered the tunnel request with this status.
        case proxyRefused(Int)
        /// The proxy's answer was not HTTP, or it closed first.
        case proxyBroken
    }

    public static func connect<Result: Sendable>(
        host: String, port: Int, proxy: HTTPProxy?, connectTimeout: TimeAmount,
        configure: @escaping @Sendable (any Channel) throws -> Result
    ) -> EventLoopFuture<Result> {
        let tunnel = proxy.map { ProxyTunnelHandler(request: $0.connectRequest(host: host, port: port)) }
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(connectTimeout)
            .channelInitializer { channel in
                guard let tunnel else { return channel.eventLoop.makeSucceededVoidFuture() }
                return channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(tunnel) }
            }
        return bootstrap.connect(host: proxy?.host ?? host, port: proxy?.port ?? port).flatMap { channel in
            let ready = tunnel?.ready(on: channel.eventLoop) ?? channel.eventLoop.makeSucceededVoidFuture()
            return ready.flatMapThrowing { try configure(channel) }.flatMapErrorThrowing { error in
                channel.close(promise: nil)
                throw error
            }
        }
    }
}

/// Sends the `CONNECT` request, reads the proxy's answer (at most 16 KiB of
/// head), and then passes bytes through untouched.
final class ProxyTunnelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let request: String
    private var promise: EventLoopPromise<Void>?
    private var head = ByteBuffer()
    private var open = false

    init(request: String) { self.request = request }

    /// The tunnel is open (or failed); on the channel's event loop.
    func ready(on loop: any EventLoop) -> EventLoopFuture<Void> {
        if open { return loop.makeSucceededVoidFuture() }
        let promise = self.promise ?? loop.makePromise(of: Void.self)
        self.promise = promise
        return promise.futureResult
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if promise == nil { promise = context.eventLoop.makePromise(of: Void.self) }
    }

    func channelActive(context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: request)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !open else { context.fireChannelRead(data); return }
        var bytes = unwrapInboundIn(data)
        head.writeBuffer(&bytes)
        let text = String(decoding: head.readableBytesView, as: UTF8.self)
        guard let end = text.range(of: "\r\n\r\n") else {
            if head.readableBytes > 16 * 1024 { fail(context, .proxyBroken) }
            return
        }
        let status = text.split(separator: "\r\n").first?.split(separator: " ")
        guard let status, status.count >= 2, status[0].hasPrefix("HTTP/1."), let code = Int(status[1]) else {
            fail(context, .proxyBroken); return
        }
        guard code == 200, text[end.upperBound...].isEmpty else {
            fail(context, code == 200 ? .proxyBroken : .proxyRefused(code)); return
        }
        open = true
        promise?.succeed()
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !open { promise?.fail(HTTPClientConnection.Failure.proxyBroken) }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if !open { promise?.fail(error); context.close(promise: nil) } else { context.fireErrorCaught(error) }
    }

    private func fail(_ context: ChannelHandlerContext, _ failure: HTTPClientConnection.Failure) {
        promise?.fail(failure)
        context.close(promise: nil)
    }
}
#endif
