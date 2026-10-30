import Crypto
import Foundation
@_spi(Testing) @testable import KoalaRelease
#if !canImport(Darwin)
import KoalaTestSupport
import NIOCore
#endif
import Testing

// S02A2B1: release-registry responses, decompressed release files and local
// release files are refused once they pass their limit, without reading or
// writing the rest first.

#if canImport(Darwin)
/// A registry whose responses can stream a large body in 64 KiB pieces,
/// without Content-Length, recording what it sent. Each test uses its own host.
private final class ReleaseRegistryFake: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case data(Int, [String: String], Data)
        case stream(Int, pieces: Int)
    }
    typealias Handler = @Sendable (URLRequest) -> Reply
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var sent: [String: Int] = [:]
    nonisolated(unsafe) private static var paths: [String: [String]] = [:]
    private let stopped = NSLock()
    nonisolated(unsafe) private var isStopped = false

    static func install(_ host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler; sent[host] = 0; paths[host] = [] }
    }
    static func bytesSent(_ host: String) -> Int { lock.withLock { sent[host] ?? 0 } }
    static func requested(_ host: String) -> [String] { lock.withLock { paths[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.paths[host, default: []].append(request.url?.path ?? "")
            return Self.handlers[host]
        }
        switch handler?(request) ?? .data(404, [:], Data()) {
        case .data(let status, let headers, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers.merging(["Content-Length": "\(body.count)"]) { a, _ in a })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            Self.lock.withLock { Self.sent[host, default: 0] += body.count }
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let status, let pieces):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let piece = Data(repeating: 0x20, count: 64 * 1024)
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

private func host() -> String { "rel-\(UUID().uuidString.prefix(8).lowercased()).test" }

/// A streamed body's length, and what the fake may have sent once the client
/// stopped reading (no socket here).
private let streamPieces = 1024
private let streamBound = 8 << 20

private func client(_ host: String) -> ReleaseRegistryClient {
    ReleaseRegistryClient(registry: host, repository: "koala/runtime", credential: nil, pinnedLeafSHA256: nil,
                          protocolClasses: [ReleaseRegistryFake.self])
}
#else
/// L05A: on Linux the same fake is a real HTTPS server per host (Linux
/// Foundation cannot route the NIO client through a URLProtocol), with the
/// same replies and records; the client pins its certificate.
private final class ReleaseRegistryFake: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        var httpMethod: String? { method }
        var url: URL? { URL(string: "https://fake\(path)") }
    }
    enum Reply: Sendable {
        case data(Int, [String: String], Data)
        case stream(Int, pieces: Int)
    }
    typealias Handler = @Sendable (Request) -> Reply
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: TestRegistryServer] = [:]

    static func start() -> String {
        let server = try! TestRegistryServer()
        lock.withLock { servers[server.host] = server }
        return server.host
    }
    static func server(_ host: String) -> TestRegistryServer { lock.withLock { servers[host]! } }
    static func install(_ host: String, _ handler: @escaping Handler) {
        server(host).serve { seen in
            switch handler(Request(method: seen.method, path: seen.path)) {
            case .data(let status, let headers, let body): .data(status, headers, body)
            case .stream(let status, let pieces): .stream(status, pieces: pieces)
            }
        }
    }
    static func bytesSent(_ host: String) -> Int { server(host).bytesSent }
    static func requested(_ host: String) -> [String] { server(host).requests.map(\.path) }
}

private func host() -> String { ReleaseRegistryFake.start() }

/// L15A: the fake counts a piece once the kernel takes it. After the client
/// stops reading, the kernel still takes up to the client's receive buffer
/// and the server's send buffer, which Linux grows to `tcp_rmem` and
/// `tcp_wmem`'s maximums. So the bound is the client's largest limit, plus
/// those two as this host sets them, plus 1 MiB for TLS records and a piece
/// in flight; the stream is at least twice the bound.
private let streamBound: Int = {
    func maximum(_ name: String) -> Int? {
        guard let text = try? String(contentsOfFile: "/proc/sys/net/ipv4/\(name)", encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isWhitespace).last.flatMap { Int($0) }
    }
    guard let receive = maximum("tcp_rmem"), let send = maximum("tcp_wmem") else { return 64 << 20 }
    return ReleaseRegistryClient.maximumManifestBytes + receive + send + (1 << 20)
}()
private let streamPieces = 2 * streamBound / (64 * 1024) + 1

private func client(_ host: String) -> ReleaseRegistryClient {
    ReleaseRegistryClient(registry: host, repository: "koala/runtime", credential: nil,
                          pinnedLeafSHA256: ReleaseRegistryFake.server(host).leafSHA256, additionalTrustRoots: [],
                          connectTimeout: .seconds(5), idleTimeout: .seconds(10))
}
#endif

private func scratch(_ tag: String) throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/s02a2b1-\(tag)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private func messageOf(_ body: () async throws -> Void) async -> String {
    do { try await body(); return "no error" } catch { return "\(error)" }
}

@Test func anOversizedReleaseTokenIsNotReadToTheEnd() async throws {
    let name = host()
    ReleaseRegistryFake.install(name) { request in
        if request.url?.path == "/token" { return .stream(200, pieces: streamPieces) }
        return .data(401, ["WWW-Authenticate": "Bearer realm=\"https://\(name)/token\",service=\"t\""], Data())
    }
    await #expect(throws: (any Error).self) { _ = try await client(name).manifest("latest") }
    #expect(ReleaseRegistryFake.bytesSent(name) < streamBound, "sent \(ReleaseRegistryFake.bytesSent(name)) of \(streamBound)")
}

/// R02T: a registry answers HEAD for an existing blob with the blob's size as
/// Content-Length and no body. Publishing over existing blobs (the lean
/// runtime's 32 MiB chunks) must find them, not refuse the reply as too large.
@Test func anExistingBlobLargerThanTheResponseLimitIsFound() async throws {
    let name = host()
    let present = "sha256:" + String(repeating: "1", count: 64)
    ReleaseRegistryFake.install(name) { request in
        guard request.httpMethod == "HEAD" else { return .data(200, ["Content-Length": "\(32 << 20)"], Data()) }
        return request.url?.path.hasSuffix(present) == true
            ? .data(200, ["Content-Length": "\(32 << 20)"], Data()) : .data(404, [:], Data())
    }
    #expect(try await client(name).blobExists(present))
    #expect(try await client(name).blobExists("sha256:" + String(repeating: "2", count: 64)) == false)
    // A body-bearing reply that declares more than the limit is still refused.
    await #expect(throws: (any Error).self) { _ = try await client(name).manifest("latest") }
}

@Test func anOversizedReleaseManifestIsNotReadToTheEnd() async throws {
    let name = host()
    ReleaseRegistryFake.install(name) { _ in .stream(200, pieces: streamPieces) }
    await #expect(throws: (any Error).self) { _ = try await client(name).manifest("latest") }
    #expect(ReleaseRegistryFake.bytesSent(name) < streamBound, "sent \(ReleaseRegistryFake.bytesSent(name)) of \(streamBound)")
}

@Test func aBlobLongerThanDeclaredIsNotDownloadedToTheEnd() async throws {
    let name = host()
    ReleaseRegistryFake.install(name) { _ in .stream(200, pieces: streamPieces) }
    let root = try scratch("blob"); defer { try? FileManager.default.removeItem(at: root) }
    let output = root.appendingPathComponent("chunk")
    await #expect(throws: (any Error).self) {
        try await client(name).blob("sha256:" + String(repeating: "0", count: 64), size: 1024, to: output)
    }
    #expect(ReleaseRegistryFake.bytesSent(name) < streamBound, "sent \(ReleaseRegistryFake.bytesSent(name)) of \(streamBound)")
    #expect(!FileManager.default.fileExists(atPath: output.path))
}

/// A registry serving one release manifest whose files are the given
/// chunk lists, in order.
private func serveRelease(_ name: String, files: [(path: String, sha256: String, chunks: [Data])]) throws -> String {
    var layers: [ReleaseOCI.Layer] = []
    var blobs: [String: Data] = [:]
    for file in files {
        for (index, chunk) in file.chunks.enumerated() {
            let digest = "sha256:" + sha(chunk)
            blobs[digest] = chunk
            layers.append(ReleaseOCI.Layer(mediaType: ReleaseOCI.chunkMediaType, digest: digest, size: Int64(chunk.count),
                                           annotations: ["org.opencontainers.image.title": file.path,
                                                         "dev.koala.chunk.index": String(index),
                                                         "dev.koala.chunk.count": String(file.chunks.count),
                                                         "dev.koala.file.sha256": file.sha256]))
        }
    }
    let config = ReleaseOCI.Descriptor(mediaType: ReleaseOCI.emptyMediaType, digest: "sha256:" + sha(ReleaseOCI.emptyConfig),
                                       size: Int64(ReleaseOCI.emptyConfig.count))
    let manifest = try JSONEncoder().encode(ReleaseOCI.Manifest(config: config, layers: layers, annotations: [:]))
    let manifestDigest = "sha256:" + sha(manifest)
    let served = blobs
    ReleaseRegistryFake.install(name) { request in
        let path = request.url?.path ?? ""
        if path.hasSuffix("/manifests/\(manifestDigest)") { return .data(200, [:], manifest) }
        if let digest = path.split(separator: "/").last.map(String.init), let blob = served[digest] {
            return .data(200, [:], blob)
        }
        return .data(404, [:], Data())
    }
    return manifestDigest
}

/// Compressed chunks of `data`, as a release publishes them.
private func compressed(_ data: Data, in root: URL) throws -> [Data] {
    let source = root.appendingPathComponent("source-\(UUID().uuidString.prefix(6))")
    try data.write(to: source)
    return try ReleaseOCI.compress(source, into: root.appendingPathComponent("c-\(UUID().uuidString.prefix(6))"))
        .map { try Data(contentsOf: $0) }
}

/// A chunk that inflates to `bytes` of zeros.
private func bomb(_ bytes: Int, in root: URL) throws -> Data {
    let source = root.appendingPathComponent("zeros-\(UUID().uuidString.prefix(6))")
    FileManager.default.createFile(atPath: source.path, contents: nil)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(atOffset: UInt64(bytes)); try handle.close()
    let chunks = try ReleaseOCI.compress(source, into: root.appendingPathComponent("b-\(UUID().uuidString.prefix(6))"))
    #expect(chunks.count == 1)
    return try Data(contentsOf: chunks[0])
}

private struct SignedIndex { let index: Data; let signature: Data; let trust: [String: Data] }

private func signedIndex(files: [ReleaseIndex.File]) throws -> SignedIndex {
    let key = Curve25519.Signing.PrivateKey()
    let index = try ReleaseJSON.encode(ReleaseIndex(version: "0.0.0-test", keyId: "test-key",
                                                    provenanceSHA256: String(repeating: "0", count: 64),
                                                    runtimes: [:], catalogs: [:], files: files))
    return SignedIndex(index: index, signature: try ReleaseSignature.sign(index, key: key, keyID: "test-key"),
                       trust: ["test-key": key.publicKey.rawRepresentation])
}

@Test func aReleaseIndexThatInflatesPastItsLimitIsRefusedBeforeItGrows() async throws {
    let root = try scratch("bomb"); defer { try? FileManager.default.removeItem(at: root) }
    let name = host()
    let signed = try signedIndex(files: [])
    let digest = try serveRelease(name, files: [
        (ReleaseIndex.fileName, sha(signed.index), [try bomb(256 << 20, in: root)]),
        (ReleaseIndex.signatureName, sha(signed.signature), try compressed(signed.signature, in: root)),
    ])
    let output = root.appendingPathComponent("out")
    let message = await messageOf {
        _ = try await ReleaseOCI.pull(digest: digest, client: client(name), trust: signed.trust, output: output)
    }
    #expect(message.contains("larger than"), "\(message)")
    let index = output.appendingPathComponent(ReleaseIndex.fileName)
    #expect(((try? ReleaseFiles.size(index)) ?? 0) <= 1 << 20, "release.json did not grow past 1 MiB")
}

@Test func aReleaseIndexInSeveralChunksIsRefused() async throws {
    let root = try scratch("split"); defer { try? FileManager.default.removeItem(at: root) }
    let name = host()
    let signed = try signedIndex(files: [])
    let parts = try compressed(signed.index, in: root)
    let digest = try serveRelease(name, files: [
        (ReleaseIndex.fileName, sha(signed.index), [parts[0], Data([0x03, 0x00])]),
        (ReleaseIndex.signatureName, sha(signed.signature), try compressed(signed.signature, in: root)),
    ])
    let message = await messageOf {
        _ = try await ReleaseOCI.pull(digest: digest, client: client(name), trust: signed.trust,
                                      output: root.appendingPathComponent("out"))
    }
    #expect(message.contains("one chunk"), "\(message)")
}

@Test func aSignedFileIsBoundedByItsSignedSizeAndChunkCount() async throws {
    let root = try scratch("signed"); defer { try? FileManager.default.removeItem(at: root) }
    let small = Data("small file".utf8)
    let file = ReleaseIndex.File(path: "lean/kernel", sha256: sha(small), sizeBytes: Int64(small.count))
    let signed = try signedIndex(files: [file])
    let index = try compressed(signed.index, in: root), signature = try compressed(signed.signature, in: root)

    // A chunk that inflates far past the signed size.
    let name = host()
    let digest = try serveRelease(name, files: [
        (ReleaseIndex.fileName, sha(signed.index), index), (ReleaseIndex.signatureName, sha(signed.signature), signature),
        (file.path, file.sha256, [try bomb(256 << 20, in: root)]),
    ])
    let output = root.appendingPathComponent("out")
    let message = await messageOf {
        _ = try await ReleaseOCI.pull(digest: digest, client: client(name), trust: signed.trust, output: output)
    }
    #expect(message.contains("larger than"), "\(message)")

    // More chunks than the signed size can need: none of them is downloaded.
    let other = host()
    let many = try serveRelease(other, files: [
        (ReleaseIndex.fileName, sha(signed.index), index), (ReleaseIndex.signatureName, sha(signed.signature), signature),
        (file.path, file.sha256, [Data([1]), Data([2]), Data([3])]),
    ])
    let refused = await messageOf {
        _ = try await ReleaseOCI.pull(digest: many, client: client(other), trust: signed.trust,
                                      output: root.appendingPathComponent("out2"))
    }
    #expect(refused.contains("chunks"), "\(refused)")
    let chunkDigests = Set([Data([1]), Data([2]), Data([3])].map { "sha256:" + sha($0) })
    #expect(!ReleaseRegistryFake.requested(other).contains { chunkDigests.contains(String($0.split(separator: "/").last ?? "")) })
}

@Test func oversizedLocalReleaseFilesAreRefusedBeforeParsing() throws {
    let root = try scratch("local"); defer { try? FileManager.default.removeItem(at: root) }
    let release = root.appendingPathComponent("release")
    try FileManager.default.createDirectory(at: release, withIntermediateDirectories: false)
    try Data(repeating: 0x20, count: (1 << 20) + 1).write(to: release.appendingPathComponent(ReleaseIndex.fileName))
    try Data("{}".utf8).write(to: release.appendingPathComponent(ReleaseIndex.signatureName))
    #expect(throws: (any Error).self) { _ = try ReleaseVerifier.verify(release, trust: [:]) }
    let message = (try? ReleaseVerifier.verify(release, trust: [:])).map { _ in "" } ?? {
        do { _ = try ReleaseVerifier.verify(release, trust: [:]); return "" } catch { return "\(error)" }
    }()
    #expect(message.contains("larger than"), "\(message)")

    try Data("{}".utf8).write(to: release.appendingPathComponent(ReleaseIndex.fileName))
    try Data(repeating: 0x20, count: (64 << 10) + 1).write(to: release.appendingPathComponent(ReleaseIndex.signatureName))
    let signature = { () -> String in
        do { _ = try ReleaseVerifier.verify(release, trust: [:]); return "" } catch { return "\(error)" }
    }()
    #expect(signature.contains("larger than"), "\(signature)")

    let trust = root.appendingPathComponent("trust.json")
    try Data(repeating: 0x20, count: (1 << 20) + 1).write(to: trust)
    let trustMessage = { () -> String in
        do { _ = try ReleaseTrust.load(trust); return "" } catch { return "\(error)" }
    }()
    #expect(trustMessage.contains("larger than"), "\(trustMessage)")
}

// L10G: a release manifest's layer digest names a file under the pull's
// directory, so one that is not `sha256:` and 64 lower-case hex digits is
// refused before anything is fetched.
@Test func aLayerDigestThatIsNotOneIsRefused() async throws {
    let root = try scratch("digest"); defer { try? FileManager.default.removeItem(at: root) }
    let name = host()
    for bad in ["sha256:../../escape", "sha256:" + String(repeating: "A", count: 64), "sha512:" + String(repeating: "0", count: 64)] {
        let layer = ReleaseOCI.Layer(mediaType: ReleaseOCI.chunkMediaType, digest: bad, size: 4,
                                     annotations: ["org.opencontainers.image.title": ReleaseIndex.fileName,
                                                   "dev.koala.chunk.index": "0", "dev.koala.chunk.count": "1",
                                                   "dev.koala.file.sha256": String(repeating: "0", count: 64)])
        let config = ReleaseOCI.Descriptor(mediaType: ReleaseOCI.emptyMediaType, digest: "sha256:" + sha(ReleaseOCI.emptyConfig),
                                           size: Int64(ReleaseOCI.emptyConfig.count))
        let manifest = try JSONEncoder().encode(ReleaseOCI.Manifest(config: config, layers: [layer], annotations: [:]))
        let digest = "sha256:" + sha(manifest)
        ReleaseRegistryFake.install(name) { request in
            (request.url?.path ?? "").hasSuffix("/manifests/\(digest)") ? .data(200, [:], manifest) : .data(404, [:], Data())
        }
        let message = await messageOf {
            _ = try await ReleaseOCI.pull(digest: digest, client: client(name), trust: [:],
                                          output: root.appendingPathComponent("out"))
        }
        #expect(message.contains("unexpected layer in the release manifest"), "\(bad): \(message)")
    }
}
