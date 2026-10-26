#if !canImport(Darwin)
import Foundation
import KoalaCore
import KoalaImage
import NIOCore
import NIOHTTP1
import NIOSSL

/// L05A: the release registry client on Linux, on KoalaImage's NIO
/// `RegistryTransport` (L06C): the system trust store or a pinned leaf, the
/// environment's HTTPS proxy (L06G2), and byte limits while a body arrives.
/// The flow and its limits are the macOS client's (`ReleaseRegistry.swift`):
/// bearer tokens from the registry's challenge (anonymous for pulls, Basic
/// credentials for pushes), monolithic uploads, manifests by digest. Keep
/// the two in step.
public final class ReleaseRegistryClient: @unchecked Sendable {
    public struct Credential { public let username: String; public let password: Data
        public init(username: String, password: Data) { self.username = username; self.password = password } }

    public static let maximumManifestBytes = 1 << 20
    /// S02A2B1: every response without a body file is at most a manifest.
    static let maximumResponseBytes = maximumManifestBytes
    static let maximumTokenBytes = 64 * 1_024
    /// ghcr.io sends blobs to a CDN: redirects are followed this many times,
    /// HTTPS only, `Authorization` only to the same origin.
    static let maximumRedirects = 5
    static let maximumRedirectBodyBytes = 64 * 1_024
    /// An upload is one chunk (at most 32 MiB, and DEFLATE's slack), held
    /// in memory while it is sent.
    static let maximumUploadBytes = Int64(ReleaseOCI.maximumChunkBytes + (1 << 20))

    let registry: String
    let repository: String
    private let credential: Credential?
    private let transport: Result<RegistryTransport, any Error>
    private var token: String?
    private let lock = NSLock()

    public convenience init(registry: String, repository: String, credential: Credential? = nil,
                            pinnedLeafSHA256: String? = nil) {
        // An upload sends 32 MiB before the registry answers; the idle limit
        // allows a slow uplink.
        self.init(registry: registry, repository: repository, credential: credential,
                  pinnedLeafSHA256: pinnedLeafSHA256, additionalTrustRoots: [],
                  connectTimeout: .seconds(30), idleTimeout: .seconds(300))
    }

    /// Tests add their registry's root and shorten the timeouts.
    @_spi(Testing) public init(registry: String, repository: String, credential: Credential?,
                               pinnedLeafSHA256: String?, additionalTrustRoots: [NIOSSLCertificate],
                               connectTimeout: TimeAmount, idleTimeout: TimeAmount) {
        self.registry = registry; self.repository = repository; self.credential = credential
        transport = Result {
            try RegistryTransport(pinnedLeafSHA256: pinnedLeafSHA256?.lowercased(),
                                  additionalTrustRoots: additionalTrustRoots,
                                  connectTimeout: connectTimeout, idleTimeout: idleTimeout)
        }
    }

    var actions: String { credential == nil ? "pull" : "push,pull" }

    // MARK: requests

    struct Response { let status: Int; let headers: HTTPHeaders; let data: Data }
    typealias Consume = (RegistryHTTPHead) throws -> (ByteBuffer) throws -> Void

    func url(_ path: String) throws -> URL {
        guard let url = URL(string: "https://\(registry)/v2/\(repository)/\(path)") else {
            throw ReleaseError.invalid("registry URL")
        }
        return url
    }

    /// Sends a request with the bearer token, obtaining one once on a 401
    /// challenge. The reply's body is kept, up to the response limit.
    func send(_ method: HTTPMethod, _ url: URL, headers: [(String, String)] = [],
              body: ByteBuffer? = nil) async throws -> Response {
        for attempt in 0..<2 {
            var all = headers
            if let token = lock.withLock({ token }) { all.append(("Authorization", "Bearer \(token)")) }
            let collected = Collected(limit: Self.maximumResponseBytes)
            let head: RegistryHTTPHead, answered: URL
            do {
                (head, answered) = try await exchange(method, url, headers: all, body: body) { head in
                    // A reply that declares more than the limit is refused unread.
                    if method != .HEAD, let length = head.contentLength, length > Int64(Self.maximumResponseBytes) {
                        throw ImageError.responseTooLarge
                    }
                    return collected.append
                }
            } catch ImageError.responseTooLarge {
                throw ReleaseError.invalid("\(registry) sent a response larger than \(Self.maximumResponseBytes) bytes")
            }
            if head.status == 401, attempt == 0, let raw = head.headers.first(name: "WWW-Authenticate") {
                // L10G: credentials go only where the registry itself asked:
                // never to a challenge from wherever a redirect ended.
                if credential != nil, !RegistryHTTPClient.redirectPreservesAuthorization(from: url, to: answered) {
                    throw ReleaseError.invalid("\(registry) redirected to another address before asking for credentials")
                }
                try await authenticate(challenge: raw)
                continue
            }
            return Response(status: head.status, headers: head.headers, data: collected.data)
        }
        throw ReleaseError.invalid("\(registry) refused the credentials")
    }

    /// One request and its redirects (GET and HEAD only): never from https
    /// to http, and `Authorization` only to the same origin.
    private func exchange(_ method: HTTPMethod, _ url: URL, headers: [(String, String)], body: ByteBuffer?,
                          consume: Consume) async throws -> (RegistryHTTPHead, URL) {
        let transport: RegistryTransport
        do { transport = try self.transport.get() } catch {
            throw ReleaseError.invalid("cannot reach \(registry): \(error)")
        }
        let follows = method == .GET || method == .HEAD
        var current = url, headers = headers
        for _ in 0...Self.maximumRedirects {
            let head: RegistryHTTPHead
            do {
                head = try await transport.send(method, current, headers: headers, body: body) { head in
                    guard follows, Self.isRedirect(head.status) else { return try consume(head) }
                    let discard = Collected(limit: Self.maximumRedirectBodyBytes)
                    return discard.append
                }
            } catch ImageError.responseTooLarge {
                // A sink's limit (the transport passes ImageError through).
                throw ImageError.responseTooLarge
            } catch let error as ReleaseError {
                throw error
            } catch {
                throw ReleaseError.invalid("cannot reach \(registry): \(error)")
            }
            guard follows, Self.isRedirect(head.status) else { return (head, current) }
            guard let location = head.headers.first(name: "Location"),
                  let next = URL(string: location, relativeTo: current)?.absoluteURL,
                  next.scheme?.lowercased() == "https" else {
                throw ReleaseError.invalid("\(registry) redirected to an address that is not https")
            }
            if !RegistryHTTPClient.redirectPreservesAuthorization(from: current, to: next) {
                headers.removeAll { $0.0.lowercased() == "authorization" }
            }
            current = next
        }
        throw ReleaseError.invalid("\(registry) redirected more than \(Self.maximumRedirects) times")
    }

    static func isRedirect(_ status: Int) -> Bool { [301, 302, 303, 307, 308].contains(status) }

    private func authenticate(challenge raw: String) async throws {
        let challenge = try RegistryChallenge.parse(raw)
        guard challenge.scheme == .bearer, let realm = challenge.parameters["realm"],
              var components = URLComponents(string: realm), components.scheme?.lowercased() == "https" else {
            throw ReleaseError.invalid("unsupported registry challenge")
        }
        var query = components.queryItems ?? []
        if let service = challenge.parameters["service"] { query.append(.init(name: "service", value: service)) }
        query.append(.init(name: "scope", value: "repository:\(repository):\(actions)"))
        components.queryItems = query
        guard let tokenURL = components.url else { throw ReleaseError.invalid("token URL") }
        var headers: [(String, String)] = []
        if let credential {
            let basic = Data("\(credential.username):".utf8) + credential.password
            headers.append(("Authorization", "Basic \(basic.base64EncodedString())"))
        }
        let collected = Collected(limit: Self.maximumTokenBytes)
        let head: RegistryHTTPHead
        do { (head, _) = try await exchange(.GET, tokenURL, headers: headers, body: nil) { _ in collected.append } }
        catch { throw ReleaseError.invalid("\(registry) did not issue a token: \(error)") }
        guard head.status == 200,
              let object = try? BoundedJSON.object(collected.data) as? [String: Any],
              let value = (object["token"] as? String) ?? (object["access_token"] as? String), !value.isEmpty else {
            throw ReleaseError.invalid("\(registry) did not issue a token (check the credentials)")
        }
        lock.withLock { token = value }
    }

    // MARK: blobs and manifests

    public func blobExists(_ digest: String) async throws -> Bool {
        try await send(.HEAD, try url("blobs/\(digest)")).status == 200
    }

    public func uploadBlob(_ file: URL, digest: String) async throws {
        let size = try ReleaseFiles.size(file)
        guard size <= Self.maximumUploadBytes else {
            throw ReleaseError.invalid("\(file.lastPathComponent) is larger than one chunk")
        }
        let data = try ReleaseFiles.read(file, maximumBytes: size)
        let started = try await send(.POST, try url("blobs/uploads/"), body: ByteBuffer())
        guard started.status == 202, let location = started.headers.first(name: "Location"),
              let base = URL(string: location, relativeTo: try url("")),
              var components = URLComponents(url: base.absoluteURL, resolvingAgainstBaseURL: true) else {
            throw ReleaseError.invalid("upload start: HTTP \(started.status)")
        }
        components.queryItems = (components.queryItems ?? []) + [.init(name: "digest", value: digest)]
        guard let target = components.url, target.scheme == "https" else { throw ReleaseError.invalid("upload URL") }
        let finished = try await send(.PUT, target, headers: [("Content-Type", "application/octet-stream")],
                                      body: ByteBuffer(bytes: data))
        guard finished.status == 201 else { throw ReleaseError.invalid("upload \(digest): HTTP \(finished.status)") }
    }

    public func putManifest(_ data: Data, mediaType: String, reference: String) async throws -> String {
        let response = try await send(.PUT, try url("manifests/\(reference)"), headers: [("Content-Type", mediaType)],
                                      body: ByteBuffer(bytes: data))
        guard response.status == 201 else { throw ReleaseError.invalid("manifest put: HTTP \(response.status)") }
        return "sha256:" + ReleaseFiles.sha256(data)
    }

    public func manifest(_ selector: String) async throws -> Data {
        let response = try await send(.GET, try url("manifests/\(selector)"),
                                      headers: [("Accept", "application/vnd.oci.image.manifest.v1+json")])
        guard response.status == 200 else { throw ReleaseError.invalid("manifest \(selector): HTTP \(response.status)") }
        guard response.data.count <= Self.maximumManifestBytes else { throw ReleaseError.invalid("manifest too large") }
        if selector.hasPrefix("sha256:"), "sha256:" + ReleaseFiles.sha256(response.data) != selector {
            throw ReleaseError.verification("the registry returned a manifest with the wrong digest")
        }
        return response.data
    }

    /// Downloads a blob to `output`, refusing more than `size` bytes and any
    /// content whose digest differs.
    public func blob(_ digest: String, size: Int64, to output: URL) async throws {
        // S02A2B1: streamed, and stopped once it passes the declared size.
        let temporary = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.lastPathComponent).\(UUID().uuidString.prefix(8)).download")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var headers: [(String, String)] = []
        if let token = lock.withLock({ token }) { headers.append(("Authorization", "Bearer \(token)")) }
        let file = DownloadFile(limit: size)
        defer { file.close() }
        let head: RegistryHTTPHead
        do {
            (head, _) = try await exchange(.GET, try url("blobs/\(digest)"), headers: headers, body: nil) { head in
                guard head.status == 200 else { return Collected(limit: Self.maximumRedirectBodyBytes).append }
                if let length = head.contentLength, length > size { throw ImageError.responseTooLarge }
                try file.open(temporary)
                return file.append
            }
            try file.finish()
        } catch ImageError.responseTooLarge {
            throw ReleaseError.verification("blob \(digest) is larger than its declared \(size) bytes")
        }
        guard head.status == 200 else { throw ReleaseError.invalid("blob \(digest): HTTP \(head.status)") }
        guard try ReleaseFiles.size(temporary) == size, "sha256:" + (try ReleaseFiles.sha256(temporary)) == digest else {
            throw ReleaseError.verification("blob \(digest) does not match its digest or size")
        }
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: temporary, to: output)
    }
}

/// A body in memory, refused once it passes its limit.
private final class Collected: @unchecked Sendable {
    private(set) var data = Data()
    let limit: Int
    init(limit: Int) { self.limit = limit }
    func append(_ buffer: ByteBuffer) throws {
        guard data.count + buffer.readableBytes <= limit else { throw ImageError.responseTooLarge }
        data.append(contentsOf: buffer.readableBytesView)
    }
}

/// A blob written to its file (owner-only) as it arrives, refused once it
/// passes its declared size.
private final class DownloadFile: @unchecked Sendable {
    private var handle: FileHandle?
    private var count: Int64 = 0
    let limit: Int64
    init(limit: Int64) { self.limit = limit }

    func open(_ url: URL) throws {
        try ReleaseFiles.write(Data(), to: url)
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ buffer: ByteBuffer) throws {
        count += Int64(buffer.readableBytes)
        guard count <= limit else { throw ImageError.responseTooLarge }
        try handle?.write(contentsOf: Data(buffer.readableBytesView))
    }

    func finish() throws { try handle?.synchronize() }
    func close() { try? handle?.close(); handle = nil }
}

#endif
