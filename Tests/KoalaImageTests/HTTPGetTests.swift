// C66: the bounded GET `koala template update` uses on Linux, against a real
// HTTPS (and plain HTTP) server: the body, other statuses unread, the size
// limit (declared and streamed), plain http only when allowed, the trust,
// the deadline, and cancellation.
#if !canImport(Darwin)
import Foundation
import KoalaHTTPClient
import KoalaTestSupport
import Testing

private func trusting(_ server: TestHTTPServer) -> HTTPClientTrust {
    .system(additionalRoots: [server.certificate.certificate])
}

private func url(_ server: TestHTTPServer, _ path: String, scheme: String = "https") -> URL {
    URL(string: "\(scheme)://localhost:\(server.port)\(path)")!
}

@Test func aGetReturnsA200sBodyAndSendsNoCredentials() async throws {
    let server = try TestHTTPServer()
    defer { server.close() }
    server.serve { _ in .data(200, ["Content-Type": "application/json"], Data("{\"serial\":7}".utf8)) }
    let result = try await HTTPGet.fetch(url(server, "/templates/index.json"), maximumBytes: 1024,
                                         trust: trusting(server), allowPlainHTTP: false, timeout: 10)
    #expect(result == .ok(Data("{\"serial\":7}".utf8)))
    let seen = try #require(server.requests.first)
    #expect(seen.method == "GET" && seen.path == "/templates/index.json")
    #expect(seen.authorization == nil && seen.headers["cookie"] == nil)
}

@Test func anotherStatusIsReturnedWithoutItsBody() async throws {
    let server = try TestHTTPServer()
    defer { server.close() }
    server.serve { request in
        request.path == "/moved" ? .data(302, ["Location": "https://elsewhere.example/"], Data())
                                 : .stream(404, pieces: 1024)  // 64 MiB the client mustn't read
    }
    for (path, code) in [("/moved", 302), ("/missing", 404)] {
        let result = try await HTTPGet.fetch(url(server, path), maximumBytes: 1024,
                                             trust: trusting(server), allowPlainHTTP: false, timeout: 10)
        #expect(result == .status(code), "\(path)")
    }
    #expect(server.requests.count == 2)  // the redirect wasn't followed
    #expect(server.bytesSent < 8 * 1024 * 1024)
}

@Test func aBodyOverTheLimitIsRefusedDeclaredOrStreamed() async throws {
    let server = try TestHTTPServer()
    defer { server.close() }
    server.serve { request in
        switch request.path {
        // Declares 2048 and sends 10: only the declared length is over.
        case "/declared": .truncate(declared: 2048, sent: Data(repeating: 0x41, count: 10))
        case "/exact": .data(200, [:], Data(repeating: 0x41, count: 1024))
        default: .stream(200, pieces: 1024)  // chunked, no Content-Length: 64 MiB
        }
    }
    for path in ["/declared", "/streamed"] {
        await #expect(throws: HTTPGet.Failure.tooLarge, "\(path)") {
            _ = try await HTTPGet.fetch(url(server, path), maximumBytes: 1024,
                                        trust: trusting(server), allowPlainHTTP: false, timeout: 10)
        }
    }
    #expect(server.bytesSent < 8 * 1024 * 1024)  // the stream stopped early
    let exact = try await HTTPGet.fetch(url(server, "/exact"), maximumBytes: 1024,
                                        trust: trusting(server), allowPlainHTTP: false, timeout: 10)
    #expect(exact == .ok(Data(repeating: 0x41, count: 1024)))
}

@Test func plainHTTPOnlyWhenAllowedAndNeverWithATrust() async throws {
    let server = try TestHTTPServer(plain: true)
    defer { server.close() }
    server.serve { _ in .data(200, [:], Data("ok".utf8)) }
    let plain = url(server, "/x", scheme: "http")
    await #expect(throws: HTTPExchange.Failure.refusedURL) {
        _ = try await HTTPGet.fetch(plain, maximumBytes: 1024, trust: nil, allowPlainHTTP: false, timeout: 10)
    }
    await #expect(throws: HTTPExchange.Failure.refusedURL) {
        _ = try await HTTPGet.fetch(plain, maximumBytes: 1024, trust: .system(additionalRoots: []),
                                    allowPlainHTTP: true, timeout: 10)
    }
    #expect(server.requests.isEmpty)
    let result = try await HTTPGet.fetch(plain, maximumBytes: 1024, trust: nil, allowPlainHTTP: true, timeout: 10)
    #expect(result == .ok(Data("ok".utf8)))
}

@Test func aServerTheTrustDoesNotAcceptIsRefused() async throws {
    let server = try TestHTTPServer()
    defer { server.close() }
    server.serve { _ in .data(200, [:], Data("secret".utf8)) }
    do {
        _ = try await HTTPGet.fetch(url(server, "/x"), maximumBytes: 1024, trust: .system(additionalRoots: []),
                                    allowPlainHTTP: false, timeout: 10)
        Issue.record("a self-signed server was accepted")
    } catch let failure as HTTPExchange.Failure {
        guard case .tls = failure else { Issue.record("not a TLS failure: \(failure)"); return }
    }
    #expect(server.requests.isEmpty)
}

@Test func aStalledServerEndsAtTheDeadline() async throws {
    let server = try TestHTTPServer()
    defer { server.close() }
    server.serve { _ in .stall }
    let start = Date()
    await #expect(throws: HTTPExchange.Failure.timeout) {
        _ = try await HTTPGet.fetch(url(server, "/x"), maximumBytes: 1024, trust: trusting(server),
                                    allowPlainHTTP: false, timeout: 1)
    }
    #expect(Date().timeIntervalSince(start) < 5)
}

@Test func cancellingTheTaskEndsAStalledFetchAtOnce() async throws {
    let server = try TestHTTPServer()
    defer { server.close() }
    server.serve { _ in .stall }
    let target = url(server, "/x"), trust = trusting(server)
    let fetch = Task { try await HTTPGet.fetch(target, maximumBytes: 1024, trust: trust, allowPlainHTTP: false, timeout: 60) }
    try await Task.sleep(for: .milliseconds(300))
    let start = Date()
    fetch.cancel()
    await #expect(throws: CancellationError.self) { _ = try await fetch.value }
    #expect(Date().timeIntervalSince(start) < 2)
}

@Test func aFailedConnectIsOneReadableClause() async throws {
    let closed = try TestHTTPServer(plain: true)
    let port = closed.port
    closed.close()  // nothing listens there now
    await #expect(throws: HTTPExchange.Failure.connect("127.0.0.1:\(port): connection refused")) {
        _ = try await HTTPGet.fetch(URL(string: "http://127.0.0.1:\(port)/x")!, maximumBytes: 1024, trust: nil,
                                    allowPlainHTTP: true, timeout: 10)
    }
    // "can't resolve HOST" is checked on a real host (C66's evidence): a
    // build container's resolver may answer even .invalid names.
}
#endif
