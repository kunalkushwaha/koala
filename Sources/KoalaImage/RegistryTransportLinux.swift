#if !canImport(Darwin)
import Crypto
import Foundation
import Glibc
import KoalaHTTPClient
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL

/// L06C: why a registry request failed below HTTP. One line each.
public enum RegistryTransportError: Error, Equatable, Sendable, CustomStringConvertible {
    case connect(String)
    case tls(String)
    case timeout
    case truncated
    case malformedResponse
    case tooManyRedirects
    case notHTTPS

    public var description: String {
        switch self {
        case .connect(let reason): "registry connection failed: \(reason)"
        case .tls(let reason): "registry TLS failed: \(reason)"
        case .timeout: "registry stopped sending for 60 seconds"
        case .truncated: "registry response ended early"
        case .malformedResponse: "registry response is not valid HTTP"
        case .tooManyRedirects: "registry redirected more than 10 times"
        case .notHTTPS: "registry URL is not https"
        }
    }
}

/// The status and headers of a response, before its body.
package struct RegistryHTTPHead: Sendable {
    package let status: Int
    package let headers: HTTPHeaders

    package var contentLength: Int64? { headers.first(name: "Content-Length").flatMap { Int64($0) } }
}

/// L06C: one HTTPS request per connection, on SwiftNIO. Unpinned, the server
/// is verified against the system trust store and its name; pinned, the
/// leaf certificate's SHA-256 must equal the pin and nothing else is
/// checked (as on macOS). The body is read with backpressure and handed to
/// a sink, which throws to stop it; that closes the connection. L05A: the
/// release tool (KoalaRelease) sends through it too, with request bodies.
package struct RegistryTransport: Sendable {
    private let context: NIOSSLContext
    private let trust: HTTPClientTrust
    private let connectTimeout: TimeAmount
    private let idleTimeout: TimeAmount

    package init(pinnedLeafSHA256: String?, additionalTrustRoots: [NIOSSLCertificate],
         connectTimeout: TimeAmount, idleTimeout: TimeAmount) throws {
        // L06D3b: the TLS rules are KoalaHTTPClient's, shared with the broker.
        // A pin that is not 64 hex characters can match no certificate.
        if let pin = pinnedLeafSHA256 {
            trust = .pinned(sha256: Self.bytes(hex: pin.lowercased()) ?? [])
        } else {
            trust = .system(additionalRoots: additionalTrustRoots)
        }
        context = try HTTPClientTLS.context(trust)
        self.connectTimeout = connectTimeout
        self.idleTimeout = idleTimeout
    }

    static func bytes(hex: String) -> [UInt8]? {
        let digits = Array(hex.utf8)
        guard digits.count == 64 else { return nil }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: 64, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    /// Sends `method url`, with `body` if given (sent with its length).
    /// `consume` sees the head and returns the body's sink; it may throw
    /// instead, to refuse the response unread.
    package func send(
        _ method: HTTPMethod, _ url: URL, headers: [(String, String)], body: ByteBuffer? = nil,
        consume: (RegistryHTTPHead) throws -> (ByteBuffer) throws -> Void
    ) async throws -> RegistryHTTPHead {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
            throw RegistryTransportError.notHTTPS
        }
        let port = url.port ?? 443
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var uri = components?.percentEncodedPath ?? "/"
        if uri.isEmpty { uri = "/" }
        if let query = components?.percentEncodedQuery { uri += "?" + query }
        let hostHeader = (bare.contains(":") ? "[\(bare)]" : bare) + (url.port.map { ":\($0)" } ?? "")

        do {
            let channel = try await connect(host: bare, port: port)
            return try await channel.executeThenClose { inbound, outbound in
                var head = HTTPRequestHead(version: .http1_1, method: method, uri: uri)
                head.headers.add(name: "Host", value: hostHeader)
                head.headers.add(name: "User-Agent", value: "koala")
                head.headers.add(name: "Connection", value: "close")
                for (name, value) in headers { head.headers.add(name: name, value: value) }
                if let body { head.headers.replaceOrAdd(name: "Content-Length", value: String(body.readableBytes)) }
                try await outbound.write(.head(head))
                if let body, body.readableBytes > 0 { try await outbound.write(.body(.byteBuffer(body))) }
                try await outbound.write(.end(nil))
                var response: RegistryHTTPHead?
                var sink: ((ByteBuffer) throws -> Void)?
                for try await part in inbound {
                    switch part {
                    case .head(let received):
                        guard response == nil else { throw RegistryTransportError.malformedResponse }
                        let value = RegistryHTTPHead(status: Int(received.status.code), headers: received.headers)
                        sink = try consume(value)
                        response = value
                    case .body(let buffer):
                        guard let sink else { throw RegistryTransportError.malformedResponse }
                        try sink(buffer)
                    case .end:
                        guard let response else { throw RegistryTransportError.malformedResponse }
                        return response
                    }
                }
                throw RegistryTransportError.truncated
            }
        } catch {
            throw Self.classify(error)
        }
    }

    private func connect(host: String, port: Int) async throws
        -> NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart> {
        let context = context, trust = trust, idle = idleTimeout
        // L06G2: through the environment's HTTPS proxy, unless NO_PROXY says not.
        let proxy = try HTTPProxy.from().flatMap { $0.applies(to: host) ? $0 : nil }
        return try await HTTPClientConnection.connect(host: host, port: port, proxy: proxy,
                                                      connectTimeout: connectTimeout) { channel in
            let pipeline = channel.pipeline.syncOperations
            try pipeline.addHandler(HTTPClientTLS.handler(context: context, trust: trust, host: host))
            try pipeline.addHTTPClientHandlers()
            try pipeline.addHandler(IdleStateHandler(readTimeout: idle))
            try pipeline.addHandler(IdleTimeoutCloser())
            return try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(wrappingChannelSynchronously: channel)
        }.get()
    }

    /// Below-HTTP failures as `RegistryTransportError`; the caller's own
    /// errors (a sink's limit, `ImageError`) pass through.
    static func classify(_ error: any Error) -> any Error {
        switch error {
        case is RegistryTransportError, is ImageError, is CancellationError: return error
        case let proxy as HTTPProxy.Failure: return RegistryTransportError.connect("\(proxy)")
        case _ where HTTPClientTLS.isTLSError(error):
            return RegistryTransportError.tls(HTTPClientTLS.reason(error))
        case let parser as HTTPParserError:
            return parser == .invalidEOFState ? RegistryTransportError.truncated : RegistryTransportError.malformedResponse
        case ChannelError.connectTimeout:
            return RegistryTransportError.connect("timed out")
        case HTTPClientConnection.Failure.proxyRefused(let code):
            return RegistryTransportError.connect("the proxy refused the tunnel (\(code))")
        case HTTPClientConnection.Failure.proxyBroken:
            return RegistryTransportError.connect("the proxy's answer was not a tunnel")
        case let channel as ChannelError where channel == .eof || channel == .ioOnClosedChannel:
            return RegistryTransportError.truncated
        default:
            return RegistryTransportError.connect(String(describing: error))
        }
    }
}

/// Turns the idle-read event into an error, which ends the response.
private final class IdleTimeoutCloser: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias InboundOut = HTTPClientResponsePart

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let idle = event as? IdleStateHandler.IdleStateEvent, idle == .read {
            context.fireErrorCaught(RegistryTransportError.timeout)
            context.close(promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }
}
#endif
