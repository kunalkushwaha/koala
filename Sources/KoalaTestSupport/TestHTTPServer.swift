// L06C, L06D3b: a real HTTP server on 127.0.0.1 for the Linux HTTP clients'
// tests (the registry client, the broker's relay): HTTPS with a self-signed
// certificate made at run time, or plain HTTP; replies chosen per request;
// a record of requests (headers and bodies) and of the body bytes it sent.
// Test support only: no product target depends on it.
#if !canImport(Darwin)
import Crypto
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import SwiftASN1
import X509

/// A request as the server saw it.
public struct SeenRequest: Sendable {
    public let method: String
    public let path: String
    public let query: [String: String]
    public let authorization: String?
    /// Lowercased names; the last value of a repeated name.
    public let headers: [String: String]
    public let body: Data
}

public enum RegistryReply: Sendable {
    /// Status, headers and a body sent with its Content-Length.
    case data(Int, [String: String], Data)
    /// 64 KiB pieces, chunked (no Content-Length), one every millisecond
    /// until the client goes away.
    case stream(Int, pieces: Int)
    /// A head declaring `declared` bytes, then `sent`, then the connection
    /// closes.
    case truncate(declared: Int, sent: Data)
    /// A head, then silence.
    case stall
    /// Status and headers, then each piece as its own chunk, `delayMs`
    /// apart (an event stream), then the end.
    case chunks(Int, [String: String], [Data], delayMs: Int)
}

/// A self-signed certificate (also its own root) and its key.
public struct TestCertificate: Sendable {
    public let certificate: NIOSSLCertificate
    public let key: NIOSSLPrivateKey
    public let leafSHA256: String
    public var leafSHA256Bytes: [UInt8] {
        stride(from: 0, to: 64, by: 2).map { offset in
            let start = leafSHA256.index(leafSHA256.startIndex, offsetBy: offset)
            return UInt8(leafSHA256[start..<leafSHA256.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    public init(dnsNames: [String] = ["localhost"], ipAddresses: [[UInt8]] = [[127, 0, 0, 1]]) throws {
        let key = P256.Signing.PrivateKey()
        let name = try DistinguishedName { CommonName("koala-test-registry") }
        let names = dnsNames.map { GeneralName.dnsName($0) }
            + ipAddresses.map { GeneralName.ipAddress(ASN1OctetString(contentBytes: $0[...])) }
        let extensions = try Certificate.Extensions {
            Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
            SubjectAlternativeNames(names)
        }
        let now = Date()
        let certificate = try Certificate(
            version: .v3, serialNumber: Certificate.SerialNumber(),
            publicKey: Certificate.PublicKey(key.publicKey),
            notValidBefore: now - 3_600, notValidAfter: now + 86_400,
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions, issuerPrivateKey: Certificate.PrivateKey(key))
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        let der = serializer.serializedBytes
        self.certificate = try NIOSSLCertificate(bytes: der, format: .der)
        self.key = try NIOSSLPrivateKey(bytes: Array(key.derRepresentation), format: .der)
        leafSHA256 = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}

public typealias TestHTTPServer = TestRegistryServer

public final class TestRegistryServer: @unchecked Sendable {
    public typealias Handler = @Sendable (SeenRequest) -> RegistryReply

    public let certificate: TestCertificate
    public let port: Int
    private let channel: any Channel
    private let lock = NSLock()
    private var seen: [SeenRequest] = []
    private var sent = 0
    private var handler: Handler = { _ in .data(404, [:], Data()) }

    /// `localhost:PORT`, as an image reference's registry.
    public var host: String { "localhost:\(port)" }
    public var requests: [SeenRequest] { lock.withLock { seen } }
    public var bytesSent: Int { lock.withLock { sent } }
    public var leafSHA256: String { certificate.leafSHA256 }

    /// `plain`: HTTP without TLS (the broker's loopback http upstreams).
    public init(certificate: TestCertificate? = nil, plain: Bool = false) throws {
        let certificate = try certificate ?? TestCertificate()
        self.certificate = certificate
        let context = plain ? nil : try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: [.certificate(certificate.certificate)], privateKey: .privateKey(certificate.key)))
        let box = ServerBox()
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let context { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context)) }
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(RegistryServerHandler(server: box))
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        port = channel.localAddress?.port ?? 0
        box.server = self
    }

    /// Replies to every request from now on.
    public func serve(_ handler: @escaping Handler) { lock.withLock { self.handler = handler } }

    public func close() { try? channel.close().wait() }

    fileprivate func reply(to request: SeenRequest) -> RegistryReply {
        let handler = lock.withLock { seen.append(request); return self.handler }
        return handler(request)
    }

    fileprivate func count(_ bytes: Int) { lock.withLock { sent += bytes } }
}

private final class ServerBox: @unchecked Sendable {
    weak var server: TestRegistryServer?
}

private final class RegistryServerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let server: ServerBox
    private var head: HTTPRequestHead?
    private var body = Data()

    init(server: ServerBox) { self.server = server }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            body = Data()
        case .body(let buffer):
            body.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard let head, let server = server.server else { context.close(promise: nil); return }
            let components = URLComponents(string: head.uri)
            var query: [String: String] = [:]
            for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
            var headers: [String: String] = [:]
            for (name, value) in head.headers { headers[name.lowercased()] = value }
            let request = SeenRequest(method: head.method.rawValue, path: components?.path ?? head.uri, query: query,
                                      authorization: head.headers.first(name: "Authorization"), headers: headers, body: body)
            respond(context: context, server: server, reply: server.reply(to: request),
                    head: request.method == "HEAD")
        }
    }

    private func respond(context: ChannelHandlerContext, server: TestRegistryServer, reply: RegistryReply, head isHead: Bool) {
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        let close: @Sendable (Result<Void, any Error>) -> Void = { _ in bound.value.close(promise: nil) }
        switch reply {
        case .data(let status, let headers, let body):
            var fields = HTTPHeaders(headers.map { ($0.key, $0.value) })
            if fields["Content-Length"].isEmpty { fields.add(name: "Content-Length", value: "\(body.count)") }
            context.write(wrapOutboundOut(.head(HTTPResponseHead(
                version: .http1_1, status: HTTPResponseStatus(statusCode: status), headers: fields))), promise: nil)
            if !isHead && !body.isEmpty {
                server.count(body.count)
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: body)))), promise: nil)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete(close)
        case .stream(let status, let pieces):
            context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(
                version: .http1_1, status: HTTPResponseStatus(statusCode: status),
                headers: ["Content-Type": "application/json"]))), promise: nil)
            let piece = ByteBuffer(repeating: 0x20, count: 64 * 1024)  // spaces: valid JSON padding
            @Sendable func next(_ remaining: Int) {
                let context = bound.value
                guard remaining > 0 else {
                    context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete(close)
                    return
                }
                context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(piece)))).whenComplete { result in
                    guard case .success = result else { return }  // the client went away
                    server.count(piece.readableBytes)
                    bound.value.eventLoop.scheduleTask(in: .milliseconds(1)) { next(remaining - 1) }
                }
            }
            next(pieces)
        case .truncate(let declared, let sent):
            context.write(wrapOutboundOut(.head(HTTPResponseHead(
                version: .http1_1, status: .ok, headers: ["Content-Length": "\(declared)"]))), promise: nil)
            server.count(sent.count)
            context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: sent))))).whenComplete(close)
        case .stall:
            context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(
                version: .http1_1, status: .ok, headers: ["Content-Length": "10"]))), promise: nil)
        case .chunks(let status, let headers, let pieces, let delay):
            context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(
                version: .http1_1, status: HTTPResponseStatus(statusCode: status),
                headers: HTTPHeaders(headers.map { ($0.key, $0.value) })))), promise: nil)
            @Sendable func piece(_ index: Int) {
                let context = bound.value
                guard index < pieces.count else {
                    context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete(close)
                    return
                }
                server.count(pieces[index].count)
                context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: pieces[index]))))).whenComplete { result in
                    guard case .success = result else { return }
                    bound.value.eventLoop.scheduleTask(in: .milliseconds(Int64(delay))) { piece(index + 1) }
                }
            }
            piece(0)
        }
    }
}
#endif
