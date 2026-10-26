import Crypto
import Foundation
import Testing
#if !canImport(Darwin)
import KoalaTestSupport
#endif
import KoalaCore
@_spi(Testing) @testable import KoalaImage

// S02A2B1: registry inputs are refused once they pass their limit, without
// reading the rest first.

/// A registry whose responses can stream a large body in 64 KiB pieces,
/// without Content-Length, recording how much was sent before the client
/// stopped reading. Each test uses its own host.
// L06C: macOS scripts the registry through URLProtocol; Linux runs a real
// HTTPS registry (TestRegistryServer). `StreamingTestRegistry` below gives
// both the same shape.
#if canImport(Darwin)
final class StreamingRegistry: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case data(Int, [String: String], Data)
        case stream(Int, pieces: Int)
    }
    typealias Handler = @Sendable (URLRequest) -> Reply
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var sent: [String: Int] = [:]
    private let stopped = NSLock()
    nonisolated(unsafe) private var isStopped = false

    static func install(_ host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler; sent[host] = 0 }
    }
    static func bytesSent(_ host: String) -> Int { lock.withLock { sent[host] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { Self.handlers[host] }
        switch handler?(request) ?? .data(404, [:], Data()) {
        case .data(let status, let headers, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers.merging(["Content-Length": "\(body.count)"]) { a, _ in a })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let status, let pieces):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let piece = Data(repeating: 0x20, count: 64 * 1024)  // spaces: valid JSON padding
            DispatchQueue.global().async {
                for _ in 0..<pieces {
                    if self.stopped.withLock({ self.isStopped }) { return }
                    Self.lock.withLock { Self.sent[host, default: 0] += piece.count }
                    self.client?.urlProtocol(self, didLoad: piece)
                    usleep(1_000)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
    override func stopLoading() { stopped.withLock { isStopped = true } }
}

private func streamingClient() -> RegistryHTTPClient {
    RegistryHTTPClient(pinnedLeafSHA256: nil, protocolClasses: [StreamingRegistry.self])
}

private func uniqueHost() -> String { "reg-\(UUID().uuidString.prefix(8).lowercased()).test" }

@Test func boundedHTTPRefusesALongBodyAndKeepsAShortOne() async throws {
    let host = uniqueHost()
    StreamingRegistry.install(host) { request in
        request.url?.path == "/long" ? .stream(200, pieces: 1024) : .data(200, [:], Data("short".utf8))
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StreamingRegistry.self]
    let session = URLSession(configuration: configuration)
    let (short, response) = try await BoundedHTTP.data(
        session, for: URLRequest(url: URL(string: "https://\(host)/short")!), maximumBytes: 5)
    #expect(short == Data("short".utf8) && response.statusCode == 200)
    await #expect(throws: BoundedHTTPError.tooLarge) {
        _ = try await BoundedHTTP.data(session, for: URLRequest(url: URL(string: "https://\(host)/short")!),
                                       maximumBytes: 4)
    }
    await #expect(throws: BoundedHTTPError.tooLarge) {
        _ = try await BoundedHTTP.data(session, for: URLRequest(url: URL(string: "https://\(host)/long")!),
                                       maximumBytes: 1 << 20)
    }
    #expect(StreamingRegistry.bytesSent(host) < 8 << 20, "sent \(StreamingRegistry.bytesSent(host))")

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("koala-bounded-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }
    _ = try await BoundedHTTP.download(session, for: URLRequest(url: URL(string: "https://\(host)/short")!),
                                       to: file, maximumBytes: 5)
    #expect(try Data(contentsOf: file) == Data("short".utf8))
    await #expect(throws: BoundedHTTPError.tooLarge) {
        _ = try await BoundedHTTP.download(session, for: URLRequest(url: URL(string: "https://\(host)/long")!),
                                           to: file, maximumBytes: 1 << 20)
    }
}

#endif

/// What a test registry answers, on either platform.
enum StreamReply: Sendable {
    case data(Int, [String: String], Data)
    /// 64 KiB pieces without Content-Length, until the client stops.
    case stream(Int, pieces: Int)
}

/// L06C: a registry that can stream a large body and counts what it sent:
/// URLProtocol on macOS, a real HTTPS registry (pinned) on Linux.
final class StreamingTestRegistry: @unchecked Sendable {
    let host: String
    #if canImport(Darwin)
    init(_ handler: @escaping @Sendable (_ method: String, _ path: String, _ host: String) -> StreamReply) throws {
        let host = uniqueHost()
        self.host = host
        StreamingRegistry.install(host) { request in
            switch handler(request.httpMethod ?? "GET", request.url?.path ?? "", host) {
            case .data(let status, let headers, let body): .data(status, headers, body)
            case .stream(let status, let pieces): .stream(status, pieces: pieces)
            }
        }
    }
    func client() -> RegistryHTTPClient { streamingClient() }
    var bytesSent: Int { StreamingRegistry.bytesSent(host) }
    #else
    private let server: TestRegistryServer
    init(_ handler: @escaping @Sendable (_ method: String, _ path: String, _ host: String) -> StreamReply) throws {
        server = try TestRegistryServer()
        let host = server.host
        self.host = host
        server.serve { request in
            switch handler(request.method, request.path, host) {
            case .data(let status, let headers, let body): .data(status, headers, body)
            case .stream(let status, let pieces): .stream(status, pieces: pieces)
            }
        }
    }
    deinit { server.close() }
    func client() -> RegistryHTTPClient { RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256) }
    var bytesSent: Int { server.bytesSent }
    #endif
}

@Test func anOversizedTokenBodyIsNotReadToTheEnd() async throws {
    let registry = try StreamingTestRegistry { _, path, host in
        if path == "/token" { return .stream(200, pieces: 1024) }  // 64 MiB
        return .data(401, ["WWW-Authenticate": "Bearer realm=\"https://\(host)/token\",service=\"t\""], Data())
    }
    let reference = try OCIReference.parse("\(registry.host)/public/app:v1")
    await #expect(throws: (any Error).self) {
        _ = try await registry.client().fetchManifest(reference: reference, selector: "v1",
                                                      credential: nil, maximumBytes: 1_024)
    }
    // The 64 KiB limit, plus what was already in flight; not 64 MiB.
    #expect(registry.bytesSent < 8 << 20, "sent \(registry.bytesSent)")
}

@Test func challengesAreBoundedAndRealOnesStillParse() throws {
    for real in ["Bearer realm=\"https://ghcr.io/token\",service=\"ghcr.io\",scope=\"repository:a/b:pull\"",
                 "Bearer realm=\"https://auth.docker.io/token\",service=\"registry.docker.io\"",
                 "Basic realm=\"Registry Realm\""] {
        #expect(throws: Never.self) { _ = try RegistryChallenge.parse(real) }
    }
    let long = "Bearer realm=\"https://r.test/token\",service=\"\(String(repeating: "s", count: 5_000))\""
    #expect(throws: ImageError.invalidChallenge) { _ = try RegistryChallenge.parse(long) }
    let many = "Bearer " + (0..<17).map { "k\($0)=\"v\"" }.joined(separator: ",")
    #expect(throws: ImageError.invalidChallenge) { _ = try RegistryChallenge.parse(many) }
    let sixteen = "Bearer " + (0..<16).map { "k\($0)=\"v\"" }.joined(separator: ",")
    #expect(throws: Never.self) { _ = try RegistryChallenge.parse(sixteen) }
}

private final class NoCredentials: RegistryCredentialStore, @unchecked Sendable {
    func store(_ credential: RegistryCredential) throws {}
    func load(id: String) throws -> RegistryCredential { throw CredentialStoreError.notFound }
    func delete(id: String) throws -> Bool { false }
}

private func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Pulls an image whose config blob is `configBytes` of valid JSON.
private func pullImage(configBytes: Int) async throws -> (ResolvedImage, Int) {
    let head = Data("{\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}".utf8)
    let config = head + Data(repeating: 0x20, count: max(0, configBytes - head.count))
    let layer = Data("layer".utf8)
    let manifest = Data("""
        {"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",\
        "config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"\(digest(config))","size":\(config.count)},\
        "layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"\(digest(layer))","size":\(layer.count)}]}
        """.utf8)
    let registry = try StreamingTestRegistry { method, path, _ in
        if method == "HEAD" { return .data(200, [:], Data()) }
        if path.hasSuffix("/manifests/v1") {
            return .data(200, ["Content-Type": "application/vnd.oci.image.manifest.v1+json",
                               "Docker-Content-Digest": digest(manifest)], manifest)
        }
        if path.hasSuffix(digest(config)) { return .data(200, [:], config) }
        if path.hasSuffix(digest(layer)) { return .data(200, [:], layer) }
        return .data(404, [:], Data())
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-s02a2b1-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("images"), state: state)
    let images = ImagePullService(http: registry.client(), content: content,
                                  credentials: CredentialUploadService(store: NoCredentials()))
    let image = try await images.pull(reference: "\(registry.host)/public/app:v1")
    return (image, config.count)
}

@Test func anImageConfigOverFourMiBIsRefusedAtPull() async throws {
    let (image, _) = try await pullImage(configBytes: 64 * 1024)
    #expect(image.layerDigests.count == 1)
    await #expect(throws: ImageError.responseTooLarge) { _ = try await pullImage(configBytes: (4 << 20) + 1) }
    #expect(ImagePullLimits().configBytes == 4 << 20)
}
