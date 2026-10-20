// L01B2: these script the URLSession registry transport, which exists only on
// macOS; Linux registry access refuses until L06 (AsyncHTTPClient).
#if canImport(Darwin)
import Foundation
import Testing
@_spi(Testing) @testable import KoalaImage

// C04B: registry authorization against a scripted registry. Each test uses
// its own host, so the shared protocol table is safe under parallel tests.
private final class ScriptedRegistry: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable { let method: String; let path: String; let authorization: String? }
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]

    static func install(_ host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler; seen[host] = [] }
    }
    static func requests(_ host: String) -> [Seen] { lock.withLock { seen[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.seen[host, default: []].append(Seen(
                method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization")))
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

/// A registry like Docker Hub: every repository request is challenged, the
/// token service issues anonymous tokens for `public/app` and login tokens
/// for `private/app` (password `right`). Bumping `generation` revokes tokens.
private final class TokenRegistry: @unchecked Sendable {
    let host = "reg-\(UUID().uuidString.prefix(8).lowercased()).test"
    private let lock = NSLock()
    private var generation = 0
    var scheme = "Bearer"
    var tokenBody: Data?

    func revoke() { lock.withLock { generation += 1 } }

    init() {
        ScriptedRegistry.install(host) { request in self.answer(request) }
    }

    private func answer(_ request: URLRequest) -> (Int, [String: String], Data) {
        let url = request.url!; let auth = request.value(forHTTPHeaderField: "Authorization")
        let gen = lock.withLock { generation }
        let right = "Basic " + Data("developer:right".utf8).base64EncodedString()
        if url.path == "/token" {
            let scope = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "scope" }?.value ?? ""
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
        let repo = url.path.contains("/v2/public/app/") ? "public/app" : "private/app"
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
    var tokenRequests: [ScriptedRegistry.Seen] { ScriptedRegistry.requests(host).filter { $0.path == "/token" } }
}

private func scriptedClient() -> RegistryHTTPClient {
    RegistryHTTPClient(pinnedLeafSHA256: nil, protocolClasses: [ScriptedRegistry.self])
}

@Test func anonymousTokenServesAPublicPullWithoutALogin() async throws {
    let registry = TokenRegistry(); let client = scriptedClient()
    try await registry.pull("public/app", nil, client: client)
    #expect(registry.tokenRequests.count == 1)
    #expect(registry.tokenRequests.allSatisfy { $0.authorization == nil }, "the token request carries no login")
    try await registry.pull("public/app", nil, client: client)
    #expect(registry.tokenRequests.count == 1, "the anonymous token is cached")
}

@Test func privateRepositoryNeedsTheRightLogin() async throws {
    let registry = TokenRegistry(); let client = scriptedClient()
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
    let registry = TokenRegistry(); let client = scriptedClient()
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
    let registry = TokenRegistry(); let client = scriptedClient()
    try await registry.pull("public/app", nil, client: client)
    registry.revoke()
    try await registry.pull("public/app", nil, client: client)
    #expect(registry.tokenRequests.count == 2, "exactly one refresh")
}

@Test func basicChallengeNeedsALogin() async throws {
    let registry = TokenRegistry(); registry.scheme = "Basic"; let client = scriptedClient()
    await #expect(throws: ImageError.unauthorized) {
        try await registry.pull("private/app", nil, client: client)
    }
    try await registry.pull("private/app", registry.login("right"), client: client)
    #expect(registry.tokenRequests.isEmpty)
}

@Test func malformedOrOversizedTokenResponsesAreRefused() async throws {
    for body in [Data("not json".utf8), Data("{\"token\":\"\"}".utf8),
                 Data("{\"token\":\"\(String(repeating: "a", count: 70_000))\"}".utf8)] {
        let registry = TokenRegistry(); registry.tokenBody = body
        await #expect(throws: ImageError.unauthorized) {
            try await registry.pull("public/app", nil, client: scriptedClient())
        }
    }
}
#endif
