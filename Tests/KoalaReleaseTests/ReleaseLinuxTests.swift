// L05A: the release tool's Linux parts: the owner-only key files, and the
// NIO registry client's pin, redirects and uploads against a real HTTPS
// server. The shared tests (ReleaseTests, ReleaseOCITests,
// ReleaseBoundsTests) also run on Linux.
#if !canImport(Darwin)
import Crypto
import Foundation
import Glibc
@_spi(Testing) @testable import KoalaRelease
import KoalaTestSupport
import NIOCore
import Testing

private func scratch(_ tag: String) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("l05a-\(tag)-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private func mode(_ path: String) -> mode_t {
    var info = stat(); lstat(path, &info); return info.st_mode & 0o7777
}

private func message(_ body: () throws -> Void) -> String {
    do { try body(); return "no error" } catch { return "\(error)" }
}

@Test func aKeyFileIsCreatedOnceAndOwnerOnly() throws {
    let root = try scratch("key"); defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("nested/keys")
    let store = try ReleaseKeyFiles(path: directory.path)
    #expect(throws: ReleaseKeyError.notFound) { try store.signingKey(keyID: "l05a-key") }
    #expect(try store.exists(keyID: "l05a-key") == false)
    let publicKey = try store.create(keyID: "l05a-key")
    let file = directory.appendingPathComponent("l05a-key.ed25519").path
    #expect(mode(directory.path) == 0o700 && mode(file) == 0o600)
    #expect(try Data(contentsOf: URL(fileURLWithPath: file)).count == 32)
    #expect(try store.exists(keyID: "l05a-key"))
    #expect(try store.signingKey(keyID: "l05a-key").publicKey.rawRepresentation == publicKey.rawRepresentation)
    let before = try Data(contentsOf: URL(fileURLWithPath: file))
    #expect(throws: ReleaseKeyError.exists, "never overwritten") { try store.create(keyID: "l05a-key") }
    #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == before)
    #expect(throws: ReleaseKeyError.invalidKeyID) { try store.create(keyID: "../escape") }
    #expect(throws: ReleaseKeyError.invalidKeyID) { try store.signingKey(keyID: "Upper") }
    // The default directory is outside Koala's data and configuration.
    #expect(ReleaseKeyFiles.defaultDirectory.lastPathComponent == "koala-release-signing")
}

@Test func anUnsafeKeyFileOrDirectoryIsRefused() throws {
    let root = try scratch("unsafe"); defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("keys")
    let store = try ReleaseKeyFiles(path: directory.path)
    _ = try store.create(keyID: "k")
    let file = directory.appendingPathComponent("k.ed25519").path

    chmod(file, 0o640)
    #expect(message { _ = try store.signingKey(keyID: "k") }.contains("is not private to the user"))
    chmod(file, 0o600)

    chmod(directory.path, 0o755)
    let open = message { _ = try store.signingKey(keyID: "k") }
    #expect(open.contains("is not a directory private to the user") && open.contains("nothing was changed"), "\(open)")
    #expect(throws: ReleaseKeyError.self, "nor is a key created there") { _ = try store.create(keyID: "other") }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("other.ed25519").path))
    chmod(directory.path, 0o700)

    // A key of the wrong size.
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
    try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
    #expect(throws: ReleaseKeyError.invalidKey) { _ = try store.signingKey(keyID: "k") }

    // A link, even to a valid private key.
    let real = try ReleaseKeyFiles(path: root.appendingPathComponent("real").path)
    _ = try real.create(keyID: "target")
    symlink(root.appendingPathComponent("real/target.ed25519").path, directory.appendingPathComponent("linked.ed25519").path)
    #expect(message { _ = try store.signingKey(keyID: "linked") }.contains("symbolic link"))

    // A linked directory.
    symlink(root.appendingPathComponent("real").path, root.appendingPathComponent("alias").path)
    let alias = try ReleaseKeyFiles(path: root.appendingPathComponent("alias").path)
    #expect(message { _ = try alias.signingKey(keyID: "target") }.contains("is not a directory private to the user"))
}

// MARK: the registry client

/// An OCI registry in memory, behind the test server: blob HEAD/GET,
/// monolithic uploads (POST, then PUT with the digest), manifests by tag or
/// digest. It checks each upload's digest, as a registry does.
final class MemoryRegistry: @unchecked Sendable {
    let server: TestRegistryServer
    private let lock = NSLock()
    private var blobs: [String: Data] = [:]
    private var manifests: [String: Data] = [:]

    init() throws {
        server = try TestRegistryServer()
        server.serve { [unowned self] request in self.reply(request) }
    }

    var uploads: Int { server.requests.filter { $0.method == "PUT" && $0.path.contains("/blobs/uploads/") }.count }

    func client(credential: ReleaseRegistryClient.Credential? = nil) -> ReleaseRegistryClient {
        ReleaseRegistryClient(registry: server.host, repository: "koala/runtime", credential: credential,
                              pinnedLeafSHA256: server.leafSHA256, additionalTrustRoots: [],
                              connectTimeout: .seconds(5), idleTimeout: .seconds(30))
    }

    private func reply(_ request: SeenRequest) -> RegistryReply {
        let path = request.path
        let prefix = "/v2/koala/runtime/"
        guard path.hasPrefix(prefix) else { return .data(404, [:], Data()) }
        let rest = String(path.dropFirst(prefix.count))
        return lock.withLock {
            switch (request.method, rest) {
            case ("POST", "blobs/uploads/"):
                return .data(202, ["Location": "\(prefix)blobs/uploads/\(UUID().uuidString)"], Data())
            case ("PUT", let upload) where upload.hasPrefix("blobs/uploads/"):
                guard let digest = request.query["digest"],
                      digest == "sha256:" + SHA256.hash(data: request.body).map({ String(format: "%02x", $0) }).joined() else {
                    return .data(400, [:], Data())
                }
                blobs[digest] = request.body
                return .data(201, [:], Data())
            case ("HEAD", let blob) where blob.hasPrefix("blobs/"):
                guard let data = blobs[String(blob.dropFirst(6))] else { return .data(404, [:], Data()) }
                return .data(200, ["Content-Length": "\(data.count)"], Data())
            case ("GET", let blob) where blob.hasPrefix("blobs/"):
                guard let data = blobs[String(blob.dropFirst(6))] else { return .data(404, [:], Data()) }
                return .data(200, [:], data)
            case ("PUT", let manifest) where manifest.hasPrefix("manifests/"):
                manifests[String(manifest.dropFirst(10))] = request.body
                return .data(201, [:], Data())
            case ("GET", let manifest) where manifest.hasPrefix("manifests/"):
                guard let data = manifests[String(manifest.dropFirst(10))] else { return .data(404, [:], Data()) }
                return .data(200, ["Content-Type": ReleaseOCI.manifestMediaType], data)
            default:
                return .data(405, [:], Data())
            }
        }
    }
}

@Test func theClientHoldsItsPinAndTheSystemTrust() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { _ in .data(200, [:], Data(#"{"schemaVersion":2}"#.utf8)) }
    func client(_ pin: String?) -> ReleaseRegistryClient {
        ReleaseRegistryClient(registry: server.host, repository: "koala/runtime", credential: nil, pinnedLeafSHA256: pin,
                              additionalTrustRoots: [], connectTimeout: .seconds(5), idleTimeout: .seconds(10))
    }
    #expect(try await client(server.leafSHA256).manifest("v1") == Data(#"{"schemaVersion":2}"#.utf8))
    #expect(try await client(server.leafSHA256.uppercased()).manifest("v1").count > 0, "a pin in capitals is the same pin")
    for pin in [String(repeating: "0", count: 64), nil] {
        await #expect(throws: ReleaseError.self, "pin \(pin ?? "none")") { _ = try await client(pin).manifest("v1") }
    }
    let requests = server.requests.count
    #expect(requests == 2, "a refused certificate sends no request: \(requests)")
}

@Test func aBlobRedirectToAnotherOriginLosesTheToken() async throws {
    // The registry issues a token, then sends blobs to another origin (a CDN).
    let certificate = try TestCertificate()
    let cdn = try TestRegistryServer(certificate: certificate); defer { cdn.close() }
    let blob = Data("chunk".utf8)
    let digest = "sha256:" + SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
    cdn.serve { _ in .data(200, [:], blob) }
    let registry = try TestRegistryServer(certificate: certificate); defer { registry.close() }
    registry.serve { request in
        if request.path == "/token" { return .data(200, [:], Data(#"{"token":"secret-token"}"#.utf8)) }
        guard request.authorization == "Bearer secret-token" else {
            return .data(401, ["WWW-Authenticate": #"Bearer realm="https://\#(registry.host)/token",service="t""#], Data())
        }
        if request.path.contains("/blobs/") {
            // Another origin: a different port, as a CDN is another host.
            return .data(307, ["Location": "https://\(cdn.host)/cdn/blob?sig=1"], Data())
        }
        return .data(200, [:], Data(#"{"schemaVersion":2}"#.utf8))
    }
    let client = ReleaseRegistryClient(registry: registry.host, repository: "koala/runtime", credential: nil,
                                       pinnedLeafSHA256: cdn.leafSHA256, additionalTrustRoots: [],
                                       connectTimeout: .seconds(5), idleTimeout: .seconds(10))
    _ = try await client.manifest("v1")
    let root = try scratch("redirect"); defer { try? FileManager.default.removeItem(at: root) }
    try await client.blob(digest, size: Int64(blob.count), to: root.appendingPathComponent("chunk"))
    #expect(try Data(contentsOf: root.appendingPathComponent("chunk")) == blob)
    #expect(registry.requests.last?.authorization == "Bearer secret-token")
    #expect(cdn.requests.count == 1 && cdn.requests[0].authorization == nil, "the CDN never sees the token")
    #expect(cdn.requests[0].query["sig"] == "1")

    // A redirect to plain http is refused, and nothing is written.
    registry.serve { request in
        if request.path.contains("/blobs/") { return .data(302, ["Location": "http://\(cdn.host)/cdn/blob"], Data()) }
        return .data(200, [:], Data())
    }
    let refused = root.appendingPathComponent("refused")
    await #expect(throws: ReleaseError.self) { try await client.blob(digest, size: Int64(blob.count), to: refused) }
    #expect(!FileManager.default.fileExists(atPath: refused.path))
}

@Test func anUploadSendsOneChunkAndRefusesALargerFile() async throws {
    let registry = try MemoryRegistry(); defer { registry.server.close() }
    let root = try scratch("upload"); defer { try? FileManager.default.removeItem(at: root) }
    let chunk = root.appendingPathComponent("chunk")
    let data = Data((0..<200_000).map { UInt8($0 % 251) })
    try data.write(to: chunk)
    let digest = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let client = registry.client()
    #expect(try await client.blobExists(digest) == false)
    try await client.uploadBlob(chunk, digest: digest)
    #expect(try await client.blobExists(digest))
    let put = registry.server.requests.first { $0.method == "PUT" }
    #expect(put?.body == data && put?.headers["content-length"] == "200000")
    // A wrong digest is the registry's 400, a one-line failure.
    let wrong = "sha256:" + String(repeating: "0", count: 64)
    let failure = await { () async -> String in
        do { try await client.uploadBlob(chunk, digest: wrong); return "no error" } catch { return "\(error)" }
    }()
    #expect(failure.contains("HTTP 400"), "\(failure)")
    // More than one chunk is never held in memory to upload.
    let large = root.appendingPathComponent("large")
    FileManager.default.createFile(atPath: large.path, contents: nil)
    let handle = try FileHandle(forWritingTo: large)
    try handle.truncate(atOffset: UInt64(ReleaseRegistryClient.maximumUploadBytes + 1)); try handle.close()
    await #expect(throws: ReleaseError.self) { try await client.uploadBlob(large, digest: wrong) }
}
#endif
