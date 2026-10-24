#if !canImport(Darwin)
import Foundation
import KoalaAPI
import KoalaCore
import NIOCore
import NIOHTTP1
import NIOSSL

/// L06C: the registry client on Linux, on `RegistryTransport` (SwiftNIO).
/// The flow and its rules are the macOS client's (`RegistryHTTPClient.swift`):
/// the same probe, challenge, token, cache and limits, with redirects
/// followed here under the shared rules. Keep the two flows in step; the
/// same `RegistryAuthTests` run against both.
public final class RegistryHTTPClient: @unchecked Sendable {
    private let transport: Result<RegistryTransport, any Error>
    private let bearerTokens = BearerTokenCache()
    static let maximumRedirects = 10
    /// A redirect's own body is discarded, up to this much.
    static let maximumRedirectBodyBytes = 64 * 1_024

    public convenience init(pinnedLeafSHA256: String? = nil) {
        self.init(pinnedLeafSHA256: pinnedLeafSHA256, additionalTrustRoots: [],
                  connectTimeout: .seconds(30), idleTimeout: .seconds(60))
    }

    /// Tests add their registry's root and shorten the timeouts.
    @_spi(Testing) public init(
        pinnedLeafSHA256: String?, additionalTrustRoots: [NIOSSLCertificate],
        connectTimeout: TimeAmount, idleTimeout: TimeAmount
    ) {
        transport = Result {
            try RegistryTransport(pinnedLeafSHA256: pinnedLeafSHA256, additionalTrustRoots: additionalTrustRoots,
                                  connectTimeout: connectTimeout, idleTimeout: idleTimeout)
        }
    }

    public func fetchManifest(
        reference: OCIReference, selector: String, credential: RegistryCredential?,
        maximumBytes: Int
    ) async throws -> RegistryResponse {
        let path = "/v2/\(reference.repository)/manifests/\(selector)"
        let accept = Self.manifestAccept
        let authorization = try await authorization(
            registry: reference.registry, repository: reference.repository, path: path,
            accept: accept, credential: credential)
        let body = BodyBuffer()
        let (head, finalURL) = try await send(
            .GET, try makeURL(registry: reference.registry, path: path), accept: accept,
            authorization: authorization
        ) { head in
            guard head.status == 200 else {
                if head.status == 401 { throw ImageError.unauthorized }
                throw ImageError.httpStatus(head.status)
            }
            if let length = head.contentLength, length > Int64(maximumBytes) { throw ImageError.responseTooLarge }
            return { try body.append($0, limit: maximumBytes) }
        }
        var headers: [String: String] = [:]
        for (name, value) in head.headers {
            let key = name.lowercased()
            headers[key] = headers[key].map { "\($0), \(value)" } ?? value
        }
        return RegistryResponse(data: body.data, status: head.status, headers: headers, finalURL: finalURL)
    }

    public func fetchBlob(
        reference: OCIReference, descriptor: OCIDescriptor,
        credential: RegistryCredential?, to output: URL, maximumBytes: Int64
    ) async throws {
        let path = "/v2/\(reference.repository)/blobs/\(descriptor.digest)"
        let accept = "application/octet-stream"
        let authorization = try await authorization(
            registry: reference.registry, repository: reference.repository,
            path: path, accept: accept, credential: credential)
        let file = BlobFile()
        defer { file.close() }
        _ = try await send(
            .GET, try makeURL(registry: reference.registry, path: path), accept: accept,
            authorization: authorization
        ) { head in
            guard head.status == 200 else { throw ImageError.httpStatus(head.status) }
            if let length = head.contentLength, length > maximumBytes { throw ImageError.responseTooLarge }
            try file.open(output)
            return { try file.write($0, limit: maximumBytes) }
        }
        try file.finish()
    }

    // MARK: Authorization (C04B), as on macOS

    private func authorization(
        registry: String, repository: String, path: String, accept: String,
        credential: RegistryCredential?
    ) async throws -> String? {
        let url = try makeURL(registry: registry, path: path)
        // C04B: tokens are per login; an anonymous token never serves a login.
        let cacheKey = "\(registry)/\(repository)/\(credential?.id ?? "anonymous")"
        if let cached = await bearerTokens.value(for: cacheKey) {
            let (head, _) = try await send(.HEAD, url, accept: accept, authorization: "Bearer \(cached)",
                                           consume: Self.discard)
            if (200...299).contains(head.status) { return "Bearer \(cached)" }
            // An expired token (Docker Hub's anonymous ones last ~5 min) is
            // dropped and fetched again once below.
            guard head.status == 401 else { throw ImageError.httpStatus(head.status) }
            await bearerTokens.remove(cacheKey)
        }
        let (head, answered) = try await send(.HEAD, url, accept: accept, authorization: nil, consume: Self.discard)
        if (200...299).contains(head.status) { return nil }
        guard head.status == 401, let raw = head.headers.first(name: "WWW-Authenticate") else {
            throw ImageError.httpStatus(head.status)
        }
        if let credential, credential.registry != registry { throw ImageError.unauthorized }
        // L10G: a login is sent only where the registry itself asked for it: a
        // challenge from wherever a redirect ended gets no credential.
        if credential != nil, !Self.redirectPreservesAuthorization(from: url, to: answered) {
            throw ImageError.unauthorized
        }
        let challenge = try RegistryChallenge.parse(raw)
        let basicHeader = credential.map {
            "Basic \((Data("\($0.username):".utf8) + $0.secret).base64EncodedString())"
        }
        if challenge.scheme == .basic {
            guard let basicHeader else { throw ImageError.unauthorized }
            return basicHeader
        }
        guard let realm = challenge.parameters["realm"], let realmURL = URL(string: realm),
              realmURL.scheme?.lowercased() == "https" else {
            throw ImageError.invalidChallenge
        }
        let requiredScope = "repository:\(repository):pull"
        if let supplied = challenge.parameters["scope"], supplied != requiredScope {
            throw ImageError.invalidChallenge
        }
        var components = URLComponents(url: realmURL, resolvingAgainstBaseURL: false)
        var query = components?.queryItems ?? []
        if let service = challenge.parameters["service"] { query.append(URLQueryItem(name: "service", value: service)) }
        query.append(URLQueryItem(name: "scope", value: requiredScope))
        components?.queryItems = query
        guard let tokenURL = components?.url else { throw ImageError.invalidChallenge }
        // No login: an anonymous token, as public registries issue (C04B).
        // S02A2B1: the limit holds while the body arrives.
        let body = BodyBuffer()
        let tokenHead: RegistryHTTPHead
        do {
            (tokenHead, _) = try await send(.GET, tokenURL, accept: nil, authorization: basicHeader) { head in
                if let length = head.contentLength, length > Int64(Self.maximumTokenBytes) {
                    throw ImageError.responseTooLarge
                }
                return { try body.append($0, limit: Self.maximumTokenBytes) }
            }
        } catch ImageError.responseTooLarge { throw ImageError.unauthorized }
        guard tokenHead.status == 200,
              let object = try? BoundedJSON.object(body.data) as? [String: Any],
              let token = (object["token"] as? String) ?? (object["access_token"] as? String),
              !token.isEmpty else { throw ImageError.unauthorized }
        await bearerTokens.insert(token, for: cacheKey)
        return "Bearer \(token)"
    }

    // MARK: Requests and redirects

    /// A `HEAD` reply has no body to keep.
    private static func discard(_ head: RegistryHTTPHead) -> (ByteBuffer) throws -> Void { { _ in } }

    /// Sends the request and follows redirects: never from https to http,
    /// and `Authorization` only to the same origin.
    private func send(
        _ method: HTTPMethod, _ url: URL, accept: String?, authorization: String?,
        consume: (RegistryHTTPHead) throws -> (ByteBuffer) throws -> Void
    ) async throws -> (RegistryHTTPHead, URL) {
        let transport = try transport.get()
        var current = url, authorization = authorization
        for _ in 0...Self.maximumRedirects {
            var headers: [(String, String)] = []
            if let accept { headers.append(("Accept", accept)) }
            if let authorization { headers.append(("Authorization", authorization)) }
            let head = try await transport.send(method, current, headers: headers) { head in
                guard Self.isRedirect(head.status) else { return try consume(head) }
                let body = BodyBuffer()
                return { try body.append($0, limit: Self.maximumRedirectBodyBytes) }
            }
            guard Self.isRedirect(head.status) else { return (head, current) }
            guard let location = head.headers.first(name: "Location"),
                  let next = URL(string: location, relativeTo: current)?.absoluteURL else {
                throw ImageError.httpStatus(head.status)
            }
            guard next.scheme?.lowercased() == "https" else { throw ImageError.insecureRedirect }
            if !Self.redirectPreservesAuthorization(from: current, to: next) { authorization = nil }
            current = next
        }
        throw RegistryTransportError.tooManyRedirects
    }

    static func isRedirect(_ status: Int) -> Bool { [301, 302, 303, 307, 308].contains(status) }

    private func makeURL(registry: String, path: String) throws -> URL {
        guard let url = URL(string: "https://\(registry)\(path)"), url.scheme == "https" else {
            throw ImageError.invalidReference
        }
        return url
    }
}

/// A response body in memory, refused once it passes its limit.
private final class BodyBuffer: @unchecked Sendable {
    private(set) var data = Data()
    func append(_ buffer: ByteBuffer, limit: Int) throws {
        guard data.count + buffer.readableBytes <= limit else { throw ImageError.responseTooLarge }
        data.append(contentsOf: buffer.readableBytesView)
    }
}

/// A blob written to its file (owner-only) as it arrives, refused once it
/// passes its limit.
private final class BlobFile: @unchecked Sendable {
    private var handle: FileHandle?
    private var count: Int64 = 0

    func open(_ url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ImageError.filesystem("create blob file")
        }
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ buffer: ByteBuffer, limit: Int64) throws {
        count += Int64(buffer.readableBytes)
        guard count <= limit else { throw ImageError.responseTooLarge }
        try handle?.write(contentsOf: Data(buffer.readableBytesView))
    }

    func finish() throws { try handle?.synchronize() }
    func close() { try? handle?.close(); handle = nil }
}

private actor BearerTokenCache {
    private var values: [String: String] = [:]
    func value(for key: String) -> String? { values[key] }
    func insert(_ value: String, for key: String) { values[key] = value }
    func remove(_ key: String) { values[key] = nil }
}
#endif
