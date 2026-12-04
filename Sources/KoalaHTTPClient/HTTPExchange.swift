#if !canImport(Darwin)
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL

/// L06D3b: one HTTP/1.1 request on its own connection, for a caller on its
/// own thread (the broker's per-request threads). The caller pulls the
/// response with `next(timeout:)`; reads from the server are held while the
/// caller has not taken what arrived, so a slow consumer slows the server
/// instead of growing a buffer, and only the caller's thread waits.
public final class HTTPExchange: @unchecked Sendable {
    public enum Part: Sendable {
        case head(status: Int, headers: [(String, String)])
        case body([UInt8])
        case end
    }

    public enum Failure: Error, Equatable, Sendable {
        case connect(String)
        case tls(String)
        /// No part arrived within the timeout given to `next`.
        case timeout
        case truncated
        case malformed
        case cancelled
        /// Plain http was not allowed for this URL, or the URL is not http(s).
        case refusedURL
    }

    /// Unread parts beyond which the server's reads are held.
    static let heldParts = 16

    private let condition = NSCondition()
    private var parts: [Part] = []
    private var failure: Failure?
    private var finished = false
    private var cancelled = false
    private var channel: (any Channel)?
    private var collector: Collector?

    public init() {}

    /// Connects and sends `method url` with `headers` and `body`. `trust` is
    /// nil only for plain http, which `allowPlainHTTP` must permit.
    public func start(method: String, url: URL, headers: [(String, String)], body: [UInt8],
                      trust: HTTPClientTrust?, allowPlainHTTP: Bool, connectTimeout: TimeAmount) throws {
        let scheme = url.scheme?.lowercased()
        guard let host = url.host, !host.isEmpty,
              scheme == "https" && trust != nil || scheme == "http" && allowPlainHTTP && trust == nil else {
            throw Failure.refusedURL
        }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var uri = components?.percentEncodedPath ?? "/"
        if uri.isEmpty { uri = "/" }
        if let query = components?.percentEncodedQuery { uri += "?" + query }
        let context: NIOSSLContext?
        do { context = try trust.map { try HTTPClientTLS.context($0) } } catch { throw Failure.tls(HTTPClientTLS.reason(error)) }
        let collector = Collector(exchange: self)
        self.collector = collector
        // L06G2: HTTPS through the environment's proxy, unless NO_PROXY says not.
        let proxy: HTTPProxy?
        do { proxy = scheme == "https" ? try HTTPProxy.from().flatMap { $0.applies(to: bare) ? $0 : nil } : nil }
        catch { throw Failure.connect("\(error)") }
        let channel: any Channel
        do {
            channel = try HTTPClientConnection.connect(host: bare, port: port, proxy: proxy,
                                                       connectTimeout: connectTimeout) { channel in
                let pipeline = channel.pipeline.syncOperations
                if let context, let trust {
                    try pipeline.addHandler(HTTPClientTLS.handler(context: context, trust: trust, host: bare))
                }
                try pipeline.addHTTPClientHandlers()
                try pipeline.addHandler(collector)
                return channel
            }.wait()
        } catch {
            throw Self.classify(error)
        }
        condition.lock()
        self.channel = channel
        let stop = cancelled
        condition.unlock()
        if stop { channel.close(promise: nil); throw Failure.cancelled }

        var head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: uri)
        head.headers.add(name: "Host", value: (bare.contains(":") ? "[\(bare)]" : bare) + (url.port.map { ":\($0)" } ?? ""))
        for (name, value) in headers { head.headers.add(name: name, value: value) }
        if !body.isEmpty || ["POST", "PUT", "PATCH"].contains(method) {
            head.headers.replaceOrAdd(name: "Content-Length", value: "\(body.count)")
        }
        head.headers.replaceOrAdd(name: "Connection", value: "close")
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        if !body.isEmpty { channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))), promise: nil) }
        channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
    }

    /// The next part of the response; waits at most `timeout` seconds.
    public func next(timeout: Double) throws -> Part {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while parts.isEmpty {
            if cancelled { throw Failure.cancelled }
            if let failure { throw failure }
            if finished { throw Failure.truncated }
            guard condition.wait(until: deadline) || !parts.isEmpty || cancelled || failure != nil || finished else {
                throw Failure.timeout
            }
        }
        let part = parts.removeFirst()
        if parts.count < Self.heldParts / 2, let collector, let channel {
            channel.eventLoop.execute { collector.resume() }
        }
        return part
    }

    /// Ends the exchange: closes the connection, and a waiting `next` throws
    /// `cancelled`. Safe from any thread, at any time.
    public func cancel() {
        condition.lock()
        cancelled = true
        let channel = self.channel
        condition.broadcast()
        condition.unlock()
        channel?.close(promise: nil)
    }

    /// Closes the connection when the caller is done.
    public func close() {
        condition.lock()
        let channel = self.channel
        condition.unlock()
        channel?.close(promise: nil)
    }

    // MARK: From the event loop

    fileprivate func deliver(_ part: Part) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if case .end = part { finished = true }
        parts.append(part)
        condition.broadcast()
        return parts.count < Self.heldParts
    }

    fileprivate func fail(_ error: any Error) {
        condition.lock()
        if failure == nil, !finished { failure = Self.classify(error) as? Failure ?? .connect("\(error)") }
        condition.broadcast()
        condition.unlock()
    }

    fileprivate func closed() {
        condition.lock()
        // A connection closed before the end of the message: truncated.
        if !finished, failure == nil { failure = .truncated }
        condition.broadcast()
        condition.unlock()
    }

    static func classify(_ error: any Error) -> any Error {
        switch error {
        case let failure as Failure: return failure
        case HTTPClientConnection.Failure.proxyRefused(let code): return Failure.connect("the proxy refused the tunnel (\(code))")
        case HTTPClientConnection.Failure.proxyBroken: return Failure.connect("the proxy's answer was not a tunnel")
        case _ where HTTPClientTLS.isTLSError(error): return Failure.tls(HTTPClientTLS.reason(error))
        case let parser as HTTPParserError: return parser == .invalidEOFState ? Failure.truncated : Failure.malformed
        case ChannelError.connectTimeout: return Failure.connect("timed out")
        case let connection as NIOConnectionError: return Failure.connect(Self.reason(connection))
        case let channel as ChannelError where channel == .eof || channel == .ioOnClosedChannel: return Failure.truncated
        default: return Failure.connect(String(describing: error))
        }
    }
}

extension HTTPExchange {
    /// C66: one readable clause for a failed connect, not NIO's nested
    /// description: "can't resolve HOST", or "HOST:PORT: connection refused"
    /// (the system's text for the first attempt's errno).
    static func reason(_ error: NIOConnectionError) -> String {
        if error.dnsAError != nil || error.dnsAAAAError != nil, error.connectionErrors.isEmpty {
            return "can't resolve \(error.host)"
        }
        let target = (error.host.contains(":") ? "[\(error.host)]" : error.host) + ":\(error.port)"
        guard let first = error.connectionErrors.first else { return "\(target): no address to connect to" }
        if let io = first.error as? IOError {
            let text = String(cString: strerror(io.errnoCode))
            return "\(target): " + text.prefix(1).lowercased() + text.dropFirst()
        }
        if case ChannelError.connectTimeout = first.error { return "\(target): timed out" }
        return "\(target): \(first.error)"
    }
}

/// Hands response parts to the exchange, and holds the channel's reads
/// while the exchange holds `heldParts` unread parts.
private final class Collector: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundIn = HTTPClientRequestPart
    typealias OutboundOut = HTTPClientRequestPart

    private weak var exchange: HTTPExchange?
    private var context: ChannelHandlerContext?
    private var full = false
    private var readHeld = false

    init(exchange: HTTPExchange) { self.exchange = exchange }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard let exchange else { return }
        let part: HTTPExchange.Part
        switch unwrapInboundIn(data) {
        case .head(let head):
            // An informational 1xx head is not the response.
            if (100..<200).contains(Int(head.status.code)) { return }
            part = .head(status: Int(head.status.code), headers: head.headers.map { ($0.name, $0.value) })
        case .body(let buffer): part = .body(Array(buffer.readableBytesView))
        case .end: part = .end
        }
        full = !exchange.deliver(part)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        exchange?.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        exchange?.closed()
        context.fireChannelInactive()
    }

    func read(context: ChannelHandlerContext) {
        if full { readHeld = true } else { context.read() }
    }

    /// The exchange has room again (on the event loop).
    func resume() {
        full = false
        if readHeld, let context { readHeld = false; context.read() }
    }
}
#endif
