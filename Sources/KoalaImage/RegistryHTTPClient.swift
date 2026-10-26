import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KoalaCore
import KoalaAPI
#if canImport(Security)
import Security
#endif

public struct RegistryResponse: Sendable {
    public let data: Data
    public let status: Int
    public let headers: [String: String]
    public let finalURL: URL
}

public struct RegistryChallenge: Equatable, Sendable {
    public enum Scheme: String, Sendable { case basic, bearer }
    public let scheme: Scheme
    public let parameters: [String: String]

    /// S02A2B1: real challenges are about 100 bytes with three parameters.
    public static let maximumBytes = 4_096
    public static let maximumParameters = 16

    public static func parse(_ value: String) throws -> RegistryChallenge {
        guard value.utf8.count <= maximumBytes else { throw ImageError.invalidChallenge }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = trimmed.firstIndex(of: " "),
              let scheme = Scheme(rawValue: trimmed[..<space].lowercased()) else {
            throw ImageError.invalidChallenge
        }
        let tail = trimmed[trimmed.index(after: space)...]
        var values: [String: String] = [:]
        var cursor = tail.startIndex
        while cursor < tail.endIndex {
            while cursor < tail.endIndex && (tail[cursor] == " " || tail[cursor] == ",") {
                cursor = tail.index(after: cursor)
            }
            guard cursor < tail.endIndex,
                  let equals = tail[cursor...].firstIndex(of: "=") else {
                throw ImageError.invalidChallenge
            }
            let key = tail[cursor..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            cursor = tail.index(after: equals)
            guard cursor < tail.endIndex, tail[cursor] == "\"" else {
                throw ImageError.invalidChallenge
            }
            cursor = tail.index(after: cursor)
            var output = "", closed = false
            while cursor < tail.endIndex {
                let character = tail[cursor]; cursor = tail.index(after: cursor)
                if character == "\"" { closed = true; break }
                if character == "\\" {
                    guard cursor < tail.endIndex else { throw ImageError.invalidChallenge }
                    output.append(tail[cursor]); cursor = tail.index(after: cursor)
                } else { output.append(character) }
            }
            guard closed, !key.isEmpty, values[key] == nil, values.count < maximumParameters else {
                throw ImageError.invalidChallenge
            }
            values[key] = output
        }
        return RegistryChallenge(scheme: scheme, parameters: values)
    }
}

/// The registry rules both platforms share (L01B2: moved unchanged out of the
/// URLSession client so the Linux client states the same ones).
extension RegistryHTTPClient {
    /// Token responses are a few hundred bytes to a few KiB.
    public static let maximumTokenBytes = 64 * 1_024
    public static let manifestAccept = [
        OCIMediaType.index, OCIMediaType.dockerIndex,
        OCIMediaType.manifest, OCIMediaType.dockerManifest,
    ].joined(separator: ", ")

    public static func redirectPreservesAuthorization(from: URL, to: URL) -> Bool {
        guard !(from.scheme?.lowercased() == "https" && to.scheme?.lowercased() != "https") else {
            return false
        }
        return RegistryOrigin.same(from, to)
    }
}

enum RegistryOrigin {
    static func same(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && effectivePort(lhs) == effectivePort(rhs)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 :
                     url.scheme?.lowercased() == "http" ? 80 : nil)
    }
}

#if canImport(Darwin)
public final class RegistryHTTPClient: @unchecked Sendable {
    private let delegate: RegistrySessionDelegate
    private let session: URLSession
    private let bearerTokens = BearerTokenCache()

    public convenience init(pinnedLeafSHA256: String? = nil) {
        self.init(pinnedLeafSHA256: pinnedLeafSHA256, protocolClasses: nil)
    }

    /// `protocolClasses` lets tests script a registry (C04B).
    init(pinnedLeafSHA256: String?, protocolClasses: [AnyClass]?) {
        self.delegate = RegistrySessionDelegate(pinnedLeafSHA256: pinnedLeafSHA256)
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration, delegate: delegate,
                                  delegateQueue: nil)
    }

    public func fetchManifest(
        reference: OCIReference, selector: String, credential: RegistryCredential?,
        maximumBytes: Int
    ) async throws -> RegistryResponse {
        let path = "/v2/\(reference.repository)/manifests/\(selector)"
        return try await fetch(
            registry: reference.registry, repository: reference.repository, path: path,
            accept: Self.manifestAccept, credential: credential, maximumBytes: maximumBytes)
    }

    public func fetchBlob(
        reference: OCIReference, descriptor: OCIDescriptor,
        credential: RegistryCredential?, to output: URL, maximumBytes: Int64
    ) async throws {
        let path = "/v2/\(reference.repository)/blobs/\(descriptor.digest)"
        let authorization = try await authorization(
            registry: reference.registry, repository: reference.repository,
            path: path, accept: "application/octet-stream", credential: credential)
        var request = try makeRequest(registry: reference.registry, path: path,
                                      accept: "application/octet-stream")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ImageError.httpStatus(0) }
        guard http.statusCode == 200 else { throw ImageError.httpStatus(http.statusCode) }
        if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
           length > maximumBytes { throw ImageError.responseTooLarge }
        FileManager.default.createFile(atPath: output.path, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        var buffer = Data(); buffer.reserveCapacity(64 * 1024)
        var count: Int64 = 0
        for try await byte in bytes {
            count += 1
            guard count <= maximumBytes else { throw ImageError.responseTooLarge }
            buffer.append(byte)
            if buffer.count >= 64 * 1024 { try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
        }
        if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
        try handle.synchronize()
    }

    private func fetch(
        registry: String, repository: String, path: String, accept: String,
        credential: RegistryCredential?, maximumBytes: Int
    ) async throws -> RegistryResponse {
        let authorization = try await authorization(
            registry: registry, repository: repository, path: path,
            accept: accept, credential: credential)
        var request = try makeRequest(registry: registry, path: path, accept: accept)
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, let finalURL = http.url else {
            throw ImageError.httpStatus(0)
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 { throw ImageError.unauthorized }
            throw ImageError.httpStatus(http.statusCode)
        }
        if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
           length > maximumBytes { throw ImageError.responseTooLarge }
        var data = Data(); data.reserveCapacity(min(maximumBytes, 256 * 1024))
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw ImageError.responseTooLarge }
            data.append(byte)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headers[key.lowercased()] = value
            }
        }
        return RegistryResponse(data: data, status: http.statusCode,
                                headers: headers, finalURL: finalURL)
    }

    private func authorization(
        registry: String, repository: String, path: String, accept: String,
        credential: RegistryCredential?
    ) async throws -> String? {
        // C04B: tokens are per login; an anonymous token never serves a login.
        let cacheKey = "\(registry)/\(repository)/\(credential?.id ?? "anonymous")"
        if let cached = await bearerTokens.value(for: cacheKey) {
            var probe = try makeRequest(registry: registry, path: path, accept: accept)
            probe.httpMethod = "HEAD"
            probe.setValue("Bearer \(cached)", forHTTPHeaderField: "Authorization")
            let (_, response) = try await session.data(for: probe)
            guard let http = response as? HTTPURLResponse else { throw ImageError.httpStatus(0) }
            if (200...299).contains(http.statusCode) { return "Bearer \(cached)" }
            // An expired token (Docker Hub's anonymous ones last ~5 min) is
            // dropped and fetched again once below.
            guard http.statusCode == 401 else { throw ImageError.httpStatus(http.statusCode) }
            await bearerTokens.remove(cacheKey)
        }
        var probe = try makeRequest(registry: registry, path: path, accept: accept)
        probe.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: probe)
        guard let http = response as? HTTPURLResponse else { throw ImageError.httpStatus(0) }
        if (200...299).contains(http.statusCode) { return nil }
        guard http.statusCode == 401,
              let raw = http.value(forHTTPHeaderField: "WWW-Authenticate") else {
            throw ImageError.httpStatus(http.statusCode)
        }
        if let credential, credential.registry != registry { throw ImageError.unauthorized }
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
        var tokenRequest = URLRequest(url: tokenURL)
        // No login: an anonymous token, as public registries issue (C04B).
        if let basicHeader { tokenRequest.setValue(basicHeader, forHTTPHeaderField: "Authorization") }
        // Real token services answer non-canonical JSON with extra fields
        // (expires_in, issued_at); bound it instead of requiring canonical form.
        // S02A2B1: the limit holds while the body arrives.
        let data: Data, tokenHTTP: HTTPURLResponse
        do { (data, tokenHTTP) = try await BoundedHTTP.data(session, for: tokenRequest, maximumBytes: Self.maximumTokenBytes) }
        catch is BoundedHTTPError { throw ImageError.unauthorized }
        guard tokenHTTP.statusCode == 200,
              let object = try? BoundedJSON.object(data) as? [String: Any],
              let token = (object["token"] as? String) ?? (object["access_token"] as? String),
              !token.isEmpty else { throw ImageError.unauthorized }
        await bearerTokens.insert(token, for: cacheKey)
        return "Bearer \(token)"
    }

    private func makeRequest(registry: String, path: String, accept: String) throws -> URLRequest {
        guard let url = URL(string: "https://\(registry)\(path)"), url.scheme == "https" else {
            throw ImageError.invalidReference
        }
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.timeoutInterval = 60
        return request
    }
}

private final class RegistrySessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pinnedLeafSHA256: String?
    init(pinnedLeafSHA256: String?) { self.pinnedLeafSHA256 = pinnedLeafSHA256?.lowercased() }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let old = response.url, let new = request.url,
              !(old.scheme?.lowercased() == "https" && new.scheme?.lowercased() != "https") else {
            completionHandler(nil); return
        }
        var redirected = request
        if !Self.sameOrigin(old, new) { redirected.setValue(nil, forHTTPHeaderField: "Authorization") }
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil); return
        }
        guard let pinnedLeafSHA256 else {
            completionHandler(.performDefaultHandling, nil); return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        let data = SecCertificateCopyData(certificate) as Data
        let observed = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard observed == pinnedLeafSHA256 else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// S02A2B3: `URLSession.bytes(for:)` (BoundedHTTP) asks the task-level
    /// method and never the session-level one, so a pin would be skipped.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool { RegistryOrigin.same(lhs, rhs) }
}

private actor BearerTokenCache {
    private var values: [String: String] = [:]
    func value(for key: String) -> String? { values[key] }
    func insert(_ value: String, for key: String) { values[key] = value }
    func remove(_ key: String) { values[key] = nil }
}
#endif
