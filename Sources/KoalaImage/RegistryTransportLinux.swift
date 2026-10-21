#if !canImport(Darwin)
import Crypto
import Foundation
import Glibc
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
struct RegistryHTTPHead: Sendable {
    let status: Int
    let headers: HTTPHeaders

    var contentLength: Int64? { headers.first(name: "Content-Length").flatMap { Int64($0) } }
}

/// L06C: one HTTPS request per connection, on SwiftNIO. Unpinned, the server
/// is verified against the system trust store and its name; pinned, the
/// leaf certificate's SHA-256 must equal the pin and nothing else is
/// checked (as on macOS). The body is read with backpressure and handed to
/// a sink, which throws to stop it; that closes the connection.
struct RegistryTransport: Sendable {
    private let context: NIOSSLContext
    private let pin: String?
    private let connectTimeout: TimeAmount
    private let idleTimeout: TimeAmount

    init(pinnedLeafSHA256: String?, additionalTrustRoots: [NIOSSLCertificate],
         connectTimeout: TimeAmount, idleTimeout: TimeAmount) throws {
        var configuration = TLSConfiguration.makeClientConfiguration()
        if pinnedLeafSHA256 != nil {
            configuration.certificateVerification = .noHostnameVerification
        } else {
            configuration.certificateVerification = .fullVerification
            if !additionalTrustRoots.isEmpty {
                configuration.additionalTrustRoots = [.certificates(additionalTrustRoots)]
            }
        }
        // A response ends on HTTP's own framing (checked below), so closing
        // need not wait for the server's close_notify; NIOSSL's default
        // waits 5 s, which every refused body would cost.
        configuration.shutdownTimeout = .milliseconds(250)
        context = try NIOSSLContext(configuration: configuration)
        pin = pinnedLeafSHA256?.lowercased()
        self.connectTimeout = connectTimeout
        self.idleTimeout = idleTimeout
    }

    /// Sends `method url`. `consume` sees the head and returns the body's
    /// sink; it may throw instead, to refuse the response unread.
    func send(
        _ method: HTTPMethod, _ url: URL, headers: [(String, String)],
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
                try await outbound.write(.head(head))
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
        let context = context, pin = pin, idle = idleTimeout
        // An IP address is never sent as SNI; NIOSSL then checks the
        // certificate against the address itself.
        let serverName = Self.isIPAddress(host) ? nil : host
        return try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(connectTimeout)
            .connect(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    let tls: NIOSSLClientHandler
                    if let pin {
                        tls = try NIOSSLClientHandler(context: context, serverHostname: serverName) { chain, promise in
                            promise.succeed(Self.leafMatches(chain, pin: pin) ? .certificateVerified : .failed)
                        }
                    } else {
                        tls = try NIOSSLClientHandler(context: context, serverHostname: serverName)
                    }
                    let pipeline = channel.pipeline.syncOperations
                    try pipeline.addHandler(tls)
                    try pipeline.addHTTPClientHandlers()
                    try pipeline.addHandler(IdleStateHandler(readTimeout: idle))
                    try pipeline.addHandler(IdleTimeoutCloser())
                    return try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(
                        wrappingChannelSynchronously: channel)
                }
            }
    }

    /// A short reason for a TLS failure, not BoringSSL's error dump.
    static func tlsReason(_ error: any Error) -> String {
        let text = String(describing: error)
        if text.contains("CERTIFICATE_VERIFY_FAILED") {
            return "the certificate is not trusted, or does not match the pinned SHA-256"
        }
        if let extra = error as? NIOSSLExtraError, extra == .failedToValidateHostname {
            return "the certificate does not match the registry's name"
        }
        if case NIOSSLError.uncleanShutdown = error { return "the connection was cut without a TLS close" }
        return "the handshake failed"
    }

    static func leafMatches(_ chain: [NIOSSLCertificate], pin: String) -> Bool {
        guard let leaf = chain.first, let der = try? leaf.toDERBytes() else { return false }
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined() == pin
    }

    static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    /// Below-HTTP failures as `RegistryTransportError`; the caller's own
    /// errors (a sink's limit, `ImageError`) pass through.
    static func classify(_ error: any Error) -> any Error {
        switch error {
        case is RegistryTransportError, is ImageError, is CancellationError: return error
        case is NIOSSLError, is NIOSSLExtraError, is BoringSSLError:
            return RegistryTransportError.tls(tlsReason(error))
        case let parser as HTTPParserError:
            return parser == .invalidEOFState ? RegistryTransportError.truncated : RegistryTransportError.malformedResponse
        case ChannelError.connectTimeout:
            return RegistryTransportError.connect("timed out")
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
