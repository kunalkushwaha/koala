// C04B: registry authorization against a scripted registry. L06C: the
// registry's logic is shared; macOS serves it through URLProtocol (as since
// C04B) and Linux through a real HTTPS registry (TestRegistryServer), with
// the client pinned to its certificate. The tests are the same on both.
import Foundation
import Testing
#if !canImport(Darwin)
import KoalaTestSupport
#endif
@_spi(Testing) @testable import KoalaImage

#if canImport(Darwin)
// Each test uses its own host, so the shared protocol table is safe under
// parallel tests.
private final class ScriptedRegistry: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var seen: [String: [SeenRequest]] = [:]

    static func install(_ host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler; seen[host] = [] }
    }
    static func requests(_ host: String) -> [SeenRequest] { lock.withLock { seen[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.seen[host, default: []].append(SeenRequest(
                method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                query: [:], authorization: request.value(forHTTPHeaderField: "Authorization")))
            return Self.handlers[host]
        }
        let (status, headers, body) = handler?(request) ?? (404, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers.merging(["Content-Length": "\(body.count)"]) { a, _ in a })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

struct SeenRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let authorization: String?
}
#endif

/// A registry like Docker Hub: every repository request is challenged, the
/// token service issues anonymous tokens for `public/app` and login tokens
/// for `private/app` (password `right`). Bumping `generation` revokes tokens.
private final class TokenRegistry: @unchecked Sendable {
    let host: String
    private let lock = NSLock()
    private var generation = 0
    var scheme = "Bearer"
    var tokenBody: Data?
    #if !canImport(Darwin)
    private let server: TestRegistryServer
    #endif

    func revoke() { lock.withLock { generation += 1 } }

    init() throws {
        #if canImport(Darwin)
        host = "reg-\(UUID().uuidString.prefix(8).lowercased()).test"
        ScriptedRegistry.install(host) { request in
            let url = request.url!
            let scope = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "scope" }?.value
            return self.answer(path: url.path, scope: scope,
                               authorization: request.value(forHTTPHeaderField: "Authorization"))
        }
        #else
        server = try TestRegistryServer()
        host = server.host
        // Weak: the server holds this handler, and this registry the server.
        server.serve { [weak self] request in
            guard let self else { return .data(404, [:], Data()) }
            let (status, headers, body) = self.answer(
                path: request.path, scope: request.query["scope"], authorization: request.authorization)
            return .data(status, headers, body)
        }
        #endif
    }

    deinit {
        #if !canImport(Darwin)
        server.close()
        #endif
    }

    /// The client for this registry: scripted on macOS, pinned on Linux.
    func client() -> RegistryHTTPClient {
        #if canImport(Darwin)
        RegistryHTTPClient(pinnedLeafSHA256: nil, protocolClasses: [ScriptedRegistry.self])
        #else
        RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256)
        #endif
    }

    private func answer(path: String, scope: String?, authorization auth: String?) -> (Int, [String: String], Data) {
        let gen = lock.withLock { generation }
        let right = "Basic " + Data("developer:right".utf8).base64EncodedString()
        if path == "/token" {
            let scope = scope ?? ""
            if let tokenBody { return (200, [:], tokenBody) }
            if scope == "repository:public/app:pull" {
                let token = auth == nil ? "anon-\(gen)" : (auth == right ? "user-\(gen)" : nil)
                guard let token else { return (403, [:], Data()) }
                // Non-canonical, with extra fields, as real token services answer.
                return (200, [:], Data("{\n \"token\": \"\(token)\", \"expires_in\": 300 }".utf8))
            }
            guard auth == right, scope == "repository:private/app:pull" else { return (403, [:], Data()) }
            return (200, [:], Data("{\"token\":\"user-\(gen)\"}".utf8))
        }
        let repo = path.contains("/v2/public/app/") ? "public/app" : "private/app"
        let accepted = repo == "public/app" ? ["Bearer anon-\(gen)", "Bearer user-\(gen)"] : ["Bearer user-\(gen)"]
        if scheme == "Basic" ? auth == right : accepted.contains(auth ?? "") {
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }
        let challenge = scheme == "Basic" ? "Basic realm=\"koala\""
            : "Bearer realm=\"https://\(host)/token\",service=\"test\",scope=\"repository:\(repo):pull\""
        return (401, ["WWW-Authenticate": challenge], Data())
    }

    func pull(_ repo: String, _ credential: RegistryCredential?, client: RegistryHTTPClient) async throws {
        let reference = try OCIReference.parse("\(host)/\(repo):v1")
        _ = try await client.fetchManifest(reference: reference, selector: "v1",
                                           credential: credential, maximumBytes: 1_024)
    }

    func login(_ password: String, registry: String? = nil) -> RegistryCredential {
        RegistryCredential(id: "login-\(password)", registry: registry ?? host,
                           username: "developer", secret: Data(password.utf8))
    }

    var tokenRequests: [SeenRequest] {
        #if canImport(Darwin)
        ScriptedRegistry.requests(host).filter { $0.path == "/token" }
        #else
        server.requests.filter { $0.path == "/token" }
        #endif
    }
}

@Test func anonymousTokenServesAPublicPullWithoutALogin() async throws {
    let registry = try TokenRegistry(); let client = registry.client()
    try await registry.pull("public/app", nil, client: client)
    #expect(registry.tokenRequests.count == 1)
    #expect(registry.tokenRequests.allSatisfy { $0.authorization == nil }, "the token request carries no login")
    try await registry.pull("public/app", nil, client: client)
    #expect(registry.tokenRequests.count == 1, "the anonymous token is cached")
}

@Test func privateRepositoryNeedsTheRightLogin() async throws {
    let registry = try TokenRegistry(); let client = registry.client()
    await #expect(throws: ImageError.unauthorized, "no login") {
        try await registry.pull("private/app", nil, client: client)
    }
    await #expect(throws: ImageError.unauthorized, "a wrong password") {
        try await registry.pull("private/app", registry.login("wrong"), client: client)
    }
    await #expect(throws: ImageError.unauthorized, "a login for another registry") {
        try await registry.pull("private/app", registry.login("right", registry: "other.test"), client: client)
    }
    try await registry.pull("private/app", registry.login("right"), client: client)
}

@Test func anonymousAndLoginTokensAreCachedSeparately() async throws {
    let registry = try TokenRegistry(); let client = registry.client()
    try await registry.pull("public/app", nil, client: client)
    try await registry.pull("public/app", registry.login("right"), client: client)
    let tokens = registry.tokenRequests
    #expect(tokens.count == 2, "a login pull fetches its own token")
    #expect(tokens.last?.authorization?.hasPrefix("Basic ") == true)
    // A wrong login is not rescued by the cached anonymous token.
    await #expect(throws: ImageError.unauthorized) {
        try await registry.pull("public/app", registry.login("wrong"), client: client)
    }
}

@Test func revokedTokenIsRefreshedOnce() async throws {
    let registry = try TokenRegistry(); let client = registry.client()
    try await registry.pull("public/app", nil, client: client)
    registry.revoke()
    try await registry.pull("public/app", nil, client: client)
    #expect(registry.tokenRequests.count == 2, "exactly one refresh")
}

@Test func basicChallengeNeedsALogin() async throws {
    let registry = try TokenRegistry(); registry.scheme = "Basic"; let client = registry.client()
    await #expect(throws: ImageError.unauthorized) {
        try await registry.pull("private/app", nil, client: client)
    }
    try await registry.pull("private/app", registry.login("right"), client: client)
    #expect(registry.tokenRequests.isEmpty)
}

@Test func malformedOrOversizedTokenResponsesAreRefused() async throws {
    for body in [Data("not json".utf8), Data("{\"token\":\"\"}".utf8),
                 Data("{\"token\":\"\(String(repeating: "a", count: 70_000))\"}".utf8)] {
        let registry = try TokenRegistry(); registry.tokenBody = body
        await #expect(throws: ImageError.unauthorized) {
            try await registry.pull("public/app", nil, client: registry.client())
        }
    }
}

#if !canImport(Darwin)
/// L10G: whether a token request carried a login.
private final class LoginSeen: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    func mark() { lock.withLock { seen = true } }
    var value: Bool { lock.withLock { seen } }
}

// L10G: the registry redirects, and the server it redirects to challenges.
// The login is never sent there: the pull fails as unauthorized, and that
// server's token service never sees the credential.
@Test func aChallengeFromWhereARedirectEndedGetsNoLogin() async throws {
    let certificate = try TestCertificate()
    let registry = try TestRegistryServer(certificate: certificate)
    let elsewhere = try TestRegistryServer(certificate: certificate)
    defer { registry.close(); elsewhere.close() }
    let login = LoginSeen()
    let other = elsewhere.host
    elsewhere.serve { request in
        if request.path == "/token" {
            if request.authorization?.hasPrefix("Basic ") == true { login.mark() }
            return .data(200, [:], Data("{\"token\":\"t\"}".utf8))
        }
        return .data(401, ["WWW-Authenticate": "Bearer realm=\"https://\(other)/token\",service=\"x\""], Data())
    }
    registry.serve { request in .data(307, ["Location": "https://\(other)\(request.path)"], Data()) }
    let client = RegistryHTTPClient(pinnedLeafSHA256: registry.leafSHA256)
    let credential = RegistryCredential(id: "login", registry: registry.host, username: "developer",
                                        secret: Data("right".utf8))
    let reference = try OCIReference.parse("\(registry.host)/private/app:v1")
    await #expect(throws: ImageError.unauthorized) {
        _ = try await client.fetchManifest(reference: reference, selector: "v1", credential: credential,
                                           maximumBytes: 1_024)
    }
    #expect(!login.value, "the login reached the server the registry redirected to")
}
#endif
