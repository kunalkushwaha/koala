// L06D3b: the broker's upstream relay and GitHub App minting on Linux,
// against real local servers (HTTPS with a pinned self-signed certificate,
// or loopback HTTP): what reaches the upstream, what reaches the guest, and
// every refusal outcome the macOS relay has.
#if !canImport(Darwin)
import Foundation
@testable import KoalaBroker
import KoalaSystem
import KoalaTestSupport
import Testing
import _CryptoExtras

private let secret = "relay-secret-l06d3b-0123456789"

/// The key `main` as a bearer token by default; `keyless` for none.
private func relayPolicy(origin: String, pin: String? = nil, keyless: Bool = false, mint: [String: Any]? = nil,
                         idle: Int = 10, timeout: Int = 60, responseMiB: Int = 8) throws -> BrokerPolicy {
    var upstream: [String: Any] = ["origin": origin]
    if let pin { upstream["tlsPinSHA256"] = pin }
    var root: [String: Any] = ["version": 2, "name": "p", "upstream": upstream]
    if !keyless {
        root["keys"] = ["main": "c"]
        root["add"] = [["header": "authorization", "value": mint == nil ? "Bearer {key:main}" : "Bearer {mint:main}"]]
    }
    if let mint { root["mint"] = ["main": mint] }
    return try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: root.merging([
        "rules": [["method": "GET", "path": "/v1/models"], ["method": "POST", "path": "/v1/chat"]],
        "requestHeaders": ["accept", "content-type"], "responseHeaders": ["content-type", "x-request-id"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": responseMiB, "timeoutSeconds": timeout,
                  "idleSeconds": idle],
    ] as [String: Any]) { $1 }))
}

private struct Relayed {
    let result: UpstreamRelay.Result
    let guest: String
}

/// Runs one relay for `method target` and returns its result and what the
/// guest received. `during` runs on another thread while the relay works.
private func relay(_ policy: BrokerPolicy, method: String = "GET", target: String = "/v1/models",
                   headers: [(String, String)] = [("accept", "application/json")], body: [UInt8] = [],
                   credential: String? = secret, credentials: [String: String]? = nil,
                   during: (@Sendable (Connection) -> Void)? = nil) throws -> Relayed {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, LibC.streamSocket, 0, &pair) == 0)
    let (brokerSide, guestSide) = (pair[0], pair[1])
    let matched = try policy.match(method: method, target: target, headers: headers)
    let request = GuestRequest(method: method, target: target, headers: headers, body: body)
    let connection = Connection(fd: brokerSide, policy: "p")
    // C28A: the keys by local name; `credential` is the key `main`.
    let keys = try (credentials ?? credential.map { ["main": $0] } ?? [:]).mapValues { try BrokerCredential(Array($0.utf8)) }
    let relay = UpstreamRelay(connection: connection, policy: policy, credentials: keys,
                              limits: policy.perVM, matched: matched, request: request)
    // The guest reads concurrently, as a real guest would.
    let received = Received()
    let reader = Thread {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = LibC.read(guestSide, &buffer, buffer.count)
            if count <= 0 { break }
            received.append(buffer[0..<count])
        }
        received.finish()
    }
    reader.start()
    if let during { Thread { during(connection) }.start() }
    let result = relay.run()
    connection.close()
    received.wait()
    LibC.close(guestSide)
    return Relayed(result: result, guest: received.text)
}

private final class Received: @unchecked Sendable {
    private let lock = NSCondition()
    private var bytes: [UInt8] = []
    private var done = false
    func append(_ more: ArraySlice<UInt8>) { lock.withLock { bytes += more } }
    func finish() { lock.lock(); done = true; lock.broadcast(); lock.unlock() }
    func wait() { lock.lock(); while !done { _ = lock.wait(until: Date().addingTimeInterval(30)) }; lock.unlock() }
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
}

/// The body of a chunked HTTP response, or nil if it is not well formed.
private func dechunked(_ response: String) -> String? {
    guard let split = response.range(of: "\r\n\r\n") else { return nil }
    var rest = Substring(response[split.upperBound...])
    var body = ""
    while let line = rest.range(of: "\r\n") {
        guard let size = Int(rest[..<line.lowerBound], radix: 16) else { return nil }
        rest = rest[line.upperBound...]
        if size == 0 { return body }
        guard rest.utf8.count >= size + 2 else { return nil }
        let end = rest.utf8.index(rest.startIndex, offsetBy: size)
        body += rest[..<end]
        rest = rest[rest.utf8.index(end, offsetBy: 2)...]  // "\r\n" is one Character, two bytes
    }
    return nil
}

private func server(plain: Bool = false, _ handler: @escaping TestHTTPServer.Handler) throws -> TestHTTPServer {
    let server = try TestHTTPServer(plain: plain)
    server.serve(handler)
    return server
}

// MARK: Success

@Test func theCredentialReachesThePinnedUpstreamAndTheResponseRelays() throws {
    let upstream = try server { _ in
        .data(200, ["Content-Type": "application/json", "X-Request-Id": "r-1", "Set-Cookie": "session=s"],
              Data("{\"data\":[]}".utf8))
    }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256)
    let relayed = try relay(policy)
    #expect(relayed.result.status == 200 && relayed.result.outcome == "ok", "\(relayed.result)")
    let seen = try #require(upstream.requests.first)
    #expect(seen.method == "GET" && seen.path == "/v1/models")
    #expect(seen.authorization == "Bearer " + secret)
    #expect(seen.headers["accept"] == "application/json")
    #expect(relayed.guest.hasPrefix("HTTP/1.1 200 "))
    #expect(relayed.guest.contains("content-type: application/json\r\n") && relayed.guest.contains("x-request-id: r-1\r\n"))
    #expect(!relayed.guest.lowercased().contains("set-cookie"), "not allowlisted")
    #expect(relayed.guest.hasSuffix("\r\n\r\n{\"data\":[]}"))
    #expect(!relayed.guest.contains(secret))
}

@Test func aPostBodyIsForwarded() throws {
    let upstream = try server { request in .data(200, ["Content-Type": "application/json"], request.body) }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256)
    let body = Array("{\"prompt\":\"hi\"}".utf8)
    let relayed = try relay(policy, method: "POST", target: "/v1/chat",
                            headers: [("content-type", "application/json")], body: body)
    #expect(relayed.result.status == 200, "\(relayed.result)")
    #expect(upstream.requests.first?.body == Data(body))
    #expect(upstream.requests.first?.headers["content-type"] == "application/json")
    #expect(relayed.guest.hasSuffix("{\"prompt\":\"hi\"}"))
}

@Test func aLoopbackHTTPUpstreamWorks() throws {
    let upstream = try server(plain: true) { _ in .data(200, ["Content-Type": "application/json"], Data("{}".utf8)) }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "http://127.0.0.1:\(upstream.port)", keyless: true)
    let relayed = try relay(policy, credential: nil)
    #expect(relayed.result.status == 200 && relayed.guest.hasSuffix("{}"), "\(relayed.result)")
}

@Test func aLoopbackHTTPUpstreamTakesAPostBody() throws {
    // C27: a model server on this computer is sent chat completions, which are POSTs.
    let upstream = try server(plain: true) { request in .data(200, ["Content-Type": "application/json"], request.body) }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "http://127.0.0.1:\(upstream.port)", keyless: true)
    let body = Array("{\"model\":\"m\"}".utf8)
    let relayed = try relay(policy, method: "POST", target: "/v1/chat",
                            headers: [("content-type", "application/json")], body: body, credential: nil)
    #expect(relayed.result.status == 200, "\(relayed.result)")
    #expect(upstream.requests.first?.body == Data(body))
    #expect(relayed.guest.hasSuffix("{\"model\":\"m\"}"))
}

/// C28A: a version 2 policy for a loopback upstream with two keys: one in a
/// header, one in the query, and fixed values in both.
private func v2RelayPolicy(port: Int) throws -> BrokerPolicy {
    try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 2, "name": "p", "upstream": ["origin": "http://127.0.0.1:\(port)/api"],
        "keys": ["a": "key-a", "b": "key-b"],
        "add": [["header": "x-api-key", "value": "{key:a}"], ["header": "x-title", "value": "koala"],
                ["query": "sig", "value": "{key:b}"], ["query": "api-version", "value": "2024-10-21"]],
        "rules": [["method": "GET", "path": "/v1/models", "query": ["page"]]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ] as [String: Any]))
}

private let keyA = "relay-key-a-c28a-0123456789", keyB = "relay-key-b-c28a-9876543210"

@Test func aVersion2PolicysAdditionsReachTheUpstreamInOrder() throws {
    let upstream = try server(plain: true) { _ in .data(200, ["Content-Type": "application/json"], Data("{}".utf8)) }
    defer { upstream.close() }
    let policy = try v2RelayPolicy(port: upstream.port)
    // The VM's own x-title (not allowed) and accept (allowed).
    let relayed = try relay(policy, target: "/v1/models?page=2",
                            headers: [("accept", "application/json"), ("x-title", "spoofed")],
                            credentials: ["a": keyA, "b": keyB])
    #expect(relayed.result.status == 200, "\(relayed.result)")
    let seen = try #require(upstream.requests.first)
    #expect(seen.path == "/api/v1/models")
    #expect(seen.headers["x-api-key"] == keyA && seen.headers["x-title"] == "koala" && seen.headers["accept"] == "application/json")
    #expect(seen.query == ["page": "2", "sig": keyB, "api-version": "2024-10-21"])
    #expect(!relayed.guest.contains(keyA) && !relayed.guest.contains(keyB))
}

@Test func aVersion2PolicyWithoutOneOfItsKeysSendsNothing() throws {
    let upstream = try server(plain: true) { _ in .data(200, ["Content-Type": "application/json"], Data("{}".utf8)) }
    defer { upstream.close() }
    let relayed = try relay(try v2RelayPolicy(port: upstream.port), credentials: ["a": keyA])
    #expect(relayed.result.status == 503 && relayed.result.outcome == "credential_unavailable", "\(relayed.result)")
    #expect(upstream.requests.isEmpty)
}

@Test func theEchoGuardWatchesEveryKeyOfAPolicy() throws {
    // The second key, echoed in the body, is caught as the first would be.
    let upstream = try server(plain: true) { _ in .data(200, ["Content-Type": "application/json"], Data("{\"echo\":\"\(keyB)\"}".utf8)) }
    defer { upstream.close() }
    let relayed = try relay(try v2RelayPolicy(port: upstream.port), credentials: ["a": keyA, "b": keyB])
    #expect(relayed.result.status == 502 && relayed.result.outcome == "credential_reflected", "\(relayed.result)")
    #expect(!relayed.guest.contains(keyB))
}

@Test func theOriginsPathPrefixGoesBeforeTheMatchedPath() throws {
    // C27: the rules match the guest's /v1/models; the upstream sees /api/v1/models.
    let upstream = try server(plain: true) { _ in .data(200, ["Content-Type": "application/json"], Data("{}".utf8)) }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "http://127.0.0.1:\(upstream.port)/api", keyless: true)
    let relayed = try relay(policy, target: "/v1/models", credential: nil)
    #expect(relayed.result.status == 200, "\(relayed.result)")
    #expect(upstream.requests.map(\.path) == ["/api/v1/models"])
    // The guest can't name the prefixed path itself: it isn't one of the rules.
    #expect(throws: (any Error).self) { _ = try policy.match(method: "GET", target: "/api/v1/models", headers: []) }
}

@Test func anEventStreamIsRelayedAsItArrives() throws {
    let events = (1...5).map { Data("data: {\"n\":\($0)}\n\n".utf8) }
    let upstream = try server { _ in .chunks(200, ["Content-Type": "text/event-stream"], events, delayMs: 20) }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256)
    let relayed = try relay(policy)
    #expect(relayed.result.status == 200 && relayed.result.outcome == "ok", "\(relayed.result)")
    #expect(relayed.guest.contains("Transfer-Encoding: chunked\r\n"))
    #expect(relayed.guest.hasSuffix("0\r\n\r\n"))
    // The echo guard holds back a tail that could start the credential, so
    // events may span chunks: compare the decoded body.
    let body = try #require(dechunked(relayed.guest))
    #expect(body == events.map { String(decoding: $0, as: UTF8.self) }.joined())
}

// MARK: Refusals

@Test func aWrongPinOrAnUntrustedUpstreamIsUpstreamTLS() throws {
    let upstream = try server { _ in .data(200, [:], Data("{}".utf8)) }
    defer { upstream.close() }
    for pin in [String(repeating: "0", count: 64), nil] {  // wrong pin; no pin, self-signed
        let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: pin)
        let relayed = try relay(policy)
        #expect(relayed.result.status == 502 && relayed.result.outcome == "upstream_tls", "\(relayed.result)")
        #expect(relayed.guest.contains(#""code":"upstream_tls""#))
    }
    #expect(upstream.requests.isEmpty, "no request after a failed handshake")
}

@Test func aRedirectIsNotFollowed() throws {
    let upstream = try server { _ in .data(302, ["Location": "https://elsewhere.example/"], Data()) }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256)
    let relayed = try relay(policy)
    #expect(relayed.result.status == 502 && relayed.result.outcome == "upstream_redirect", "\(relayed.result)")
    #expect(upstream.requests.count == 1)
}

@Test func aReflectedCredentialIsRefused() throws {
    let upstream = try server { request in
        .data(200, ["Content-Type": "application/json"], Data("{\"echo\":\"\(request.authorization ?? "")\"}".utf8))
    }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256)
    let relayed = try relay(policy)
    #expect(relayed.result.status == 502 && relayed.result.outcome == "credential_reflected", "\(relayed.result)")
    #expect(!relayed.guest.contains(secret))

    // Mid-stream, in an event stream: the stream ends with an error event.
    let streaming = try server { _ in
        .chunks(200, ["Content-Type": "text/event-stream"],
                [Data("data: {\"n\":1}\n\n".utf8), Data("data: {\"leak\":\"\(secret)\"}\n\n".utf8)], delayMs: 20)
    }
    defer { streaming.close() }
    let streamed = try relay(try relayPolicy(origin: "https://localhost:\(streaming.port)", pin: streaming.leafSHA256))
    #expect(streamed.result.outcome == "credential_reflected", "\(streamed.result)")
    #expect(streamed.guest.contains("event: error") && streamed.guest.contains("credential_reflected"))
    #expect(!streamed.guest.contains(secret))
}

@Test func aResponseOverTheLimitIsRefusedEarly() throws {
    let upstream = try server { _ in .stream(200, pieces: 1024) }  // 64 MiB
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256, responseMiB: 1)
    let relayed = try relay(policy)
    #expect(relayed.result.status == 502 && relayed.result.outcome == "response_too_large", "\(relayed.result)")
    #expect(upstream.bytesSent < 8 << 20, "sent \(upstream.bytesSent)")
}

@Test func aSilentUpstreamIsIdleAndASlowOneTimesOut() throws {
    let upstream = try server { _ in .stall }
    defer { upstream.close() }
    let started = Date()
    let idle = try relay(try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256, idle: 1))
    #expect(idle.result.status == 504 && idle.result.outcome == "upstream_idle", "\(idle.result)")
    #expect(Date().timeIntervalSince(started) < 5)

    // Bytes keep coming (so never idle), but the whole request takes too long.
    let slow = try server { _ in
        .chunks(200, ["Content-Type": "text/event-stream"], (1...40).map { Data("data: \($0)\n\n".utf8) }, delayMs: 100)
    }
    defer { slow.close() }
    let timedOut = try relay(try relayPolicy(origin: "https://localhost:\(slow.port)", pin: slow.leafSHA256,
                                             idle: 1, timeout: 1))
    #expect(timedOut.result.outcome == "upstream_timeout", "\(timedOut.result)")
}

@Test func aCancelMidStreamEndsTheRequestWithItsReason() throws {
    let upstream = try server { _ in
        .chunks(200, ["Content-Type": "text/event-stream"], (1...50).map { Data("data: \($0)\n\n".utf8) }, delayMs: 100)
    }
    defer { upstream.close() }
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256)
    let started = Date()
    let relayed = try relay(policy) { connection in
        Thread.sleep(forTimeInterval: 0.5)
        connection.cancel(503, "policy_changed")
    }
    #expect(relayed.result.outcome == "policy_changed", "\(relayed.result)")
    #expect(relayed.guest.contains("event: error") && relayed.guest.contains("policy_changed"))
    #expect(Date().timeIntervalSince(started) < 4, "ended at the cancel, not after 5 s of events")
}

@Test func nothingListeningIsUpstreamError() throws {
    let upstream = try server { _ in .stall }
    let port = upstream.port
    upstream.close()
    let relayed = try relay(try relayPolicy(origin: "https://localhost:\(port)", pin: String(repeating: "a", count: 64)))
    #expect(relayed.result.status == 502 && relayed.result.outcome == "upstream_error", "\(relayed.result)")
}

// MARK: GitHub App minting

private func appPolicy(_ upstream: TestHTTPServer, pin: String) throws -> (BrokerPolicy, BrokerPolicy.Minter) {
    // GitHub's token request, as the github template writes it.
    let policy = try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: pin, mint: [
        "kind": "github-app", "key": "main", "appId": "123456", "installationId": 789,
        "request": ["method": "POST", "path": "/app/installations/{installationId}/access_tokens",
                    "headers": ["accept": "application/vnd.github+json", "x-github-api-version": "2022-11-28"]],
        "answer": ["status": 201, "token": "token", "expiresAt": "expires_at"], "reserved": ["/app", "/installation"],
    ])
    let minter = try #require(policy.mints["main"])
    return (policy, minter)
}

private func appKey() throws -> BrokerCredential {
    let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
    return try BrokerCredential(try GitHubAppKey.normalize(Array(Data(key.derRepresentation).base64EncodedString().utf8)))
}

@Test func aGitHubAppTokenIsMintedFromThePinnedOrigin() throws {
    let now = Date().timeIntervalSince1970
    let expires = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now + 3600))
    let upstream = try server { _ in
        .data(201, ["Content-Type": "application/json"], Data("{\"token\":\"ghs_l06d3bMintedToken\",\"expires_at\":\"\(expires)\"}".utf8))
    }
    defer { upstream.close() }
    let (policy, app) = try appPolicy(upstream, pin: upstream.leafSHA256)
    let token = try Minting.mint(policy: policy, minter: app, key: try appKey(), now: now)
    #expect(String(decoding: token.credential.raw, as: UTF8.self) == "ghs_l06d3bMintedToken")
    let seen = try #require(upstream.requests.first)
    #expect(seen.method == "POST" && seen.path == "/app/installations/789/access_tokens")
    #expect(seen.authorization?.hasPrefix("Bearer ey") == true, "a JWT")
    #expect(seen.headers["x-github-api-version"] == "2022-11-28" && seen.headers["user-agent"] == "koala-broker")
}

/// C28B: a v2 policy's minter, as its file says: the origin's path prefix,
/// its own path, headers and answer fields; the token goes where add puts it,
/// and the key it signs with never reaches the upstream.
@Test func aVersion2MinterMintsAsConfiguredAndTheTokenGoesWhereAddSaysIt() throws {
    let now = Date().timeIntervalSince1970
    let expires = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now + 3600))
    let upstream = try server { request in
        request.path == "/api/v3/mint/789"
            ? .data(200, ["Content-Type": "application/json"], Data("{\"access\":\"c28b-minted-token-0123\",\"until\":\"\(expires)\"}".utf8))
            : .data(200, ["Content-Type": "application/json"], Data("{}".utf8))
    }
    defer { upstream.close() }
    let policy = try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 2, "name": "p",
        "upstream": ["origin": "https://localhost:\(upstream.port)/api/v3", "tlsPinSHA256": upstream.leafSHA256],
        "keys": ["app": "gh-app-key"],
        "mint": ["gh": ["kind": "github-app", "key": "app", "appId": "123456", "installationId": 789,
                        "request": ["method": "POST", "path": "/mint/{installationId}", "headers": ["x-mint-version": "7"]],
                        "answer": ["status": 200, "token": "access", "expiresAt": "until"], "reserved": ["/mint"]]],
        "add": [["header": "authorization", "value": "token {mint:gh}"]],
        "rules": [["method": "GET", "path": "/v1/models"]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ] as [String: Any]))
    let key = try appKey()
    let token = try Minting.mint(policy: policy, minter: try #require(policy.mints["gh"]), key: key, now: now)
    #expect(String(decoding: token.credential.raw, as: UTF8.self) == "c28b-minted-token-0123")
    let minted = try #require(upstream.requests.first)
    #expect(minted.method == "POST" && minted.path == "/api/v3/mint/789")
    #expect(minted.authorization?.hasPrefix("Bearer ey") == true, "the kind's JWT")
    #expect(minted.headers["x-mint-version"] == "7" && minted.headers["user-agent"] == "koala-broker")
    #expect(minted.headers["x-github-api-version"] == nil, "only the policy's headers")

    let relayed = try relay(policy, credentials: ["app": String(decoding: key.raw, as: UTF8.self),
                                                  mintedKey("gh"): "c28b-minted-token-0123"])
    #expect(relayed.result.status == 200, "\(relayed.result)")
    let sent = try #require(upstream.requests.last)
    #expect(sent.path == "/api/v3/v1/models" && sent.authorization == "token c28b-minted-token-0123")
    let keyText = String(decoding: key.raw.prefix(40), as: UTF8.self)
    #expect(!sent.headers.values.contains { $0.contains(keyText) } && sent.body.isEmpty, "the App's key never leaves the broker")
}

@Test func mintingFailsClosed() throws {
    let refusing = try server { _ in .data(401, [:], Data("{\"message\":\"Bad credentials\"}".utf8)) }
    defer { refusing.close() }
    let (refused, app) = try appPolicy(refusing, pin: refusing.leafSHA256)
    #expect(throws: MintFailure(status: 401, reason: "refused")) {
        _ = try Minting.mint(policy: refused, minter: app, key: try appKey(), now: Date().timeIntervalSince1970)
    }
    let (wrongPin, _) = try appPolicy(refusing, pin: String(repeating: "0", count: 64))
    #expect(throws: MintFailure(status: 0, reason: "upstream_error")) {
        _ = try Minting.mint(policy: wrongPin, minter: app, key: try appKey(), now: Date().timeIntervalSince1970)
    }
    #expect(refusing.requests.count == 1, "the wrong pin sent nothing")
}
#endif

#if !canImport(Darwin)
/// L06G2: the relay goes through the environment's HTTPS proxy, the pin still
/// checked end to end.
@Test func theRelayGoesThroughTheProxy() throws {
    let upstream = try TestHTTPServer(); defer { upstream.close() }
    upstream.serve { _ in .data(200, ["Content-Type": "application/json"], Data("{}".utf8)) }
    let proxy = try TestConnectProxy(); defer { proxy.close() }
    setenv("HTTPS_PROXY", proxy.url, 1)
    defer { unsetenv("HTTPS_PROXY") }
    let relayed = try relay(try relayPolicy(origin: "https://localhost:\(upstream.port)", pin: upstream.leafSHA256))
    #expect(relayed.result.status == 200, "\(relayed.result)")
    #expect(proxy.tunnels == [.init(target: "localhost:\(upstream.port)", authorization: nil)])
    #expect(upstream.requests.first?.authorization == "Bearer " + secret)
}
#endif
