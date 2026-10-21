#if canImport(Darwin)
import Crypto
import Foundation
import KoalaCore
import KoalaImage
import Security

/// A minimal OCI distribution client for runtime releases (R01C): bearer
/// tokens from the registry's challenge (anonymous for pulls of public
/// repositories, Basic credentials for pushes), monolithic blob uploads,
/// manifests by digest. HTTPS only; an optional pinned leaf for tests.
public final class ReleaseRegistryClient: @unchecked Sendable {
    public struct Credential { public let username: String; public let password: Data
        public init(username: String, password: Data) { self.username = username; self.password = password } }

    public static let maximumManifestBytes = 1 << 20
    /// S02A2B1: every response without a body file is at most a manifest.
    static let maximumResponseBytes = maximumManifestBytes
    static let maximumTokenBytes = 64 * 1_024

    let registry: String
    let repository: String
    private let credential: Credential?
    private let session: URLSession
    private let delegate: PinningDelegate
    private var token: String?
    private let lock = NSLock()

    public convenience init(registry: String, repository: String, credential: Credential? = nil,
                            pinnedLeafSHA256: String? = nil) {
        self.init(registry: registry, repository: repository, credential: credential,
                  pinnedLeafSHA256: pinnedLeafSHA256, protocolClasses: nil)
    }

    /// `protocolClasses` lets tests answer with a scripted registry.
    init(registry: String, repository: String, credential: Credential?, pinnedLeafSHA256: String?,
         protocolClasses: [AnyClass]?) {
        self.registry = registry; self.repository = repository; self.credential = credential
        delegate = PinningDelegate(pinned: pinnedLeafSHA256?.lowercased())
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 120
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    var actions: String { credential == nil ? "pull" : "push,pull" }

    // MARK: requests

    func url(_ path: String) throws -> URL {
        guard let url = URL(string: "https://\(registry)/v2/\(repository)/\(path)") else {
            throw ReleaseError.invalid("registry URL")
        }
        return url
    }

    /// Sends a request, obtaining a bearer token once on a 401 challenge.
    func send(_ make: () throws -> URLRequest, body: URL? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            var request = try make()
            if let token = lock.withLock({ token }) { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (data, response): (Data, URLResponse)
            do {
                // Upload replies come from the maintainer's own registry,
                // authenticated, when publishing; they stay unbounded.
                if let body { (data, response) = try await session.upload(for: request, fromFile: body) }
                else { (data, response) = try await BoundedHTTP.data(session, for: request, maximumBytes: Self.maximumResponseBytes) }
            } catch BoundedHTTPError.tooLarge {
                throw ReleaseError.invalid("\(registry) sent a response larger than \(Self.maximumResponseBytes) bytes")
            } catch {
                throw ReleaseError.invalid("cannot reach \(registry): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else { throw ReleaseError.invalid("no HTTP response") }
            if http.statusCode == 401, attempt == 0,
               let raw = http.value(forHTTPHeaderField: "WWW-Authenticate") {
                try await authenticate(challenge: raw)
                continue
            }
            return (data, http)
        }
        throw ReleaseError.invalid("\(registry) refused the credentials")
    }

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
        var request = URLRequest(url: tokenURL)
        if let credential {
            let basic = Data("\(credential.username):".utf8) + credential.password
            request.setValue("Basic \(basic.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await BoundedHTTP.data(session, for: request, maximumBytes: Self.maximumTokenBytes) }
        catch { throw ReleaseError.invalid("\(registry) did not issue a token: \(error)") }
        guard response.statusCode == 200,
              let object = try? BoundedJSON.object(data) as? [String: Any],
              let value = (object["token"] as? String) ?? (object["access_token"] as? String), !value.isEmpty else {
            throw ReleaseError.invalid("\(registry) did not issue a token (check the credentials)")
        }
        lock.withLock { token = value }
    }

    // MARK: blobs and manifests

    public func blobExists(_ digest: String) async throws -> Bool {
        let (_, http) = try await send { var r = URLRequest(url: try url("blobs/\(digest)")); r.httpMethod = "HEAD"; return r }
        return http.statusCode == 200
    }

    public func uploadBlob(_ file: URL, digest: String) async throws {
        let (_, started) = try await send {
            var r = URLRequest(url: try url("blobs/uploads/")); r.httpMethod = "POST"
            r.setValue("0", forHTTPHeaderField: "Content-Length"); return r
        }
        guard started.statusCode == 202, let location = started.value(forHTTPHeaderField: "Location"),
              let base = URL(string: location, relativeTo: try url("")),
              var components = URLComponents(url: base.absoluteURL, resolvingAgainstBaseURL: true) else {
            throw ReleaseError.invalid("upload start: HTTP \(started.statusCode)")
        }
        components.queryItems = (components.queryItems ?? []) + [.init(name: "digest", value: digest)]
        guard let target = components.url, target.scheme == "https" else { throw ReleaseError.invalid("upload URL") }
        let (_, finished) = try await send({
            var r = URLRequest(url: target); r.httpMethod = "PUT"
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type"); return r
        }, body: file)
        guard finished.statusCode == 201 else { throw ReleaseError.invalid("upload \(digest): HTTP \(finished.statusCode)") }
    }

    public func putManifest(_ data: Data, mediaType: String, reference: String) async throws -> String {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("koala-manifest-\(UUID().uuidString)")
        try data.write(to: temporary); defer { try? FileManager.default.removeItem(at: temporary) }
        let (_, http) = try await send({
            var r = URLRequest(url: try url("manifests/\(reference)")); r.httpMethod = "PUT"
            r.setValue(mediaType, forHTTPHeaderField: "Content-Type"); return r
        }, body: temporary)
        guard http.statusCode == 201 else { throw ReleaseError.invalid("manifest put: HTTP \(http.statusCode)") }
        return "sha256:" + ReleaseFiles.sha256(data)
    }

    public func manifest(_ selector: String) async throws -> Data {
        let (data, http) = try await send {
            var r = URLRequest(url: try url("manifests/\(selector)"))
            r.setValue("application/vnd.oci.image.manifest.v1+json", forHTTPHeaderField: "Accept"); return r
        }
        guard http.statusCode == 200 else { throw ReleaseError.invalid("manifest \(selector): HTTP \(http.statusCode)") }
        guard data.count <= Self.maximumManifestBytes else { throw ReleaseError.invalid("manifest too large") }
        if selector.hasPrefix("sha256:"), "sha256:" + ReleaseFiles.sha256(data) != selector {
            throw ReleaseError.verification("the registry returned a manifest with the wrong digest")
        }
        return data
    }

    /// Downloads a blob to `output`, refusing more than `size` bytes and any
    /// content whose digest differs.
    public func blob(_ digest: String, size: Int64, to output: URL) async throws {
        // S02A2B1: streamed, and stopped once it passes the declared size.
        let temporary = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.lastPathComponent).\(UUID().uuidString.prefix(8)).download")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let http: HTTPURLResponse
        do {
            var request = URLRequest(url: try url("blobs/\(digest)"))
            if let token = lock.withLock({ token }) { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            http = try await BoundedHTTP.download(session, for: request, to: temporary, maximumBytes: size)
        } catch BoundedHTTPError.tooLarge {
            throw ReleaseError.verification("blob \(digest) is larger than its declared \(size) bytes")
        } catch {
            throw ReleaseError.invalid("cannot reach \(registry): \(error.localizedDescription)")
        }
        guard http.statusCode == 200 else { throw ReleaseError.invalid("blob \(digest): HTTP \(http.statusCode)") }
        guard try ReleaseFiles.size(temporary) == size, "sha256:" + (try ReleaseFiles.sha256(temporary)) == digest else {
            throw ReleaseError.verification("blob \(digest) does not match its digest or size")
        }
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: temporary, to: output)
    }
}

/// Leaf pinning for test registries; cross-origin redirects lose the
/// Authorization header (ghcr.io redirects blobs to a CDN).
private final class PinningDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let pinned: String?
    init(pinned: String?) { self.pinned = pinned }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let old = response.url, let new = request.url, new.scheme?.lowercased() == "https" else {
            completionHandler(nil); return
        }
        var redirected = request
        if old.host?.lowercased() != new.host?.lowercased() || old.port != new.port {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, let pinned else {
            completionHandler(.performDefaultHandling, nil); return
        }
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) }).joined() == pinned else {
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
}
#endif
