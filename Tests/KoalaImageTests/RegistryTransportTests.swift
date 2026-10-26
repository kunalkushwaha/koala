// L06C: the Linux registry transport against a real HTTPS registry: pinning
// and trust, redirects, byte limits while a body arrives, truncation, the
// idle timeout, and blob files.
#if !canImport(Darwin)
import Crypto
import Foundation
import NIOCore
import NIOSSL
import Testing
#if !canImport(Darwin)
import KoalaTestSupport
#endif
@_spi(Testing) @testable import KoalaImage

private let manifestBody = Data("{\"schemaVersion\":2}".utf8)

private func reference(_ server: TestRegistryServer, host: String? = nil) throws -> OCIReference {
    try OCIReference.parse("\(host ?? server.host)/public/app:v1")
}

private func fetch(_ client: RegistryHTTPClient, _ reference: OCIReference, maximumBytes: Int = 1_024) async throws
    -> RegistryResponse {
    try await client.fetchManifest(reference: reference, selector: "v1", credential: nil, maximumBytes: maximumBytes)
}

/// A registry with no auth whose manifest is `manifestBody`.
private func openRegistry(_ certificate: TestCertificate? = nil) throws -> TestRegistryServer {
    let server = try TestRegistryServer(certificate: certificate)
    server.serve { request in
        request.method == "HEAD" ? .data(200, [:], Data()) : .data(200, ["Content-Type": "application/json"], manifestBody)
    }
    return server
}

private func unpinned(trusting server: TestRegistryServer?, idle: TimeAmount = .seconds(60)) -> RegistryHTTPClient {
    RegistryHTTPClient(pinnedLeafSHA256: nil, additionalTrustRoots: server.map { [$0.certificate.certificate] } ?? [],
                       connectTimeout: .seconds(5), idleTimeout: idle)
}

/// The transport error a refused request ends with.
private func transportError(_ body: () async throws -> Void) async -> RegistryTransportError? {
    do { try await body(); return nil } catch let error as RegistryTransportError { return error } catch { return nil }
}

// MARK: Pinning and trust

@Test func theRightPinPassesAndAWrongPinIsRefused() async throws {
    let server = try openRegistry(); defer { server.close() }
    let response = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server))
    #expect(response.data == manifestBody && response.status == 200)
    #expect(response.headers["content-type"] == "application/json")
    // The pin is compared case-insensitively, as on macOS.
    _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256.uppercased()), try reference(server))

    let wrong = String(repeating: "0", count: 64)
    let error = await transportError { _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: wrong), try reference(server)) }
    #expect(error == .tls("the certificate is not trusted, or does not match the pinned SHA-256"))
    // The refused handshake sent no request.
    #expect(server.requests.count == 2 * 2)  // HEAD and GET for each of the two good fetches
}

/// Pinned means pinned: the name is not checked, as on macOS.
@Test func aPinnedRegistryNeedNotMatchItsName() async throws {
    let other = try TestCertificate(dnsNames: ["other.test"], ipAddresses: [])
    let server = try openRegistry(other); defer { server.close() }
    _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server))
}

@Test func anUnpinnedSelfSignedRegistryIsRefused() async throws {
    let server = try openRegistry(); defer { server.close() }
    let error = await transportError { _ = try await fetch(RegistryHTTPClient(), try reference(server)) }
    #expect(error == .tls("the certificate is not trusted, or does not match the pinned SHA-256"))
    #expect(server.requests.isEmpty)
}

@Test func anUnpinnedRegistryWithATrustedRootPassesByNameAndByAddress() async throws {
    let server = try openRegistry(); defer { server.close() }
    _ = try await fetch(unpinned(trusting: server), try reference(server))
    _ = try await fetch(unpinned(trusting: server), try reference(server, host: "127.0.0.1:\(server.port)"))
}

@Test func anUnpinnedRegistryWhoseNameDoesNotMatchIsRefused() async throws {
    let other = try TestCertificate(dnsNames: ["other.test"], ipAddresses: [])
    let server = try openRegistry(other); defer { server.close() }
    for host in [server.host, "127.0.0.1:\(server.port)"] {
        let error = await transportError { _ = try await fetch(unpinned(trusting: server), try reference(server, host: host)) }
        #expect(error == .tls("the certificate does not match the server's name"), "\(host)")
    }
    #expect(server.requests.isEmpty)
}

// MARK: Redirects

/// A blob redirected to another origin (a CDN) arrives without the
/// registry's `Authorization`; a same-origin redirect keeps it.
@Test func redirectsKeepAuthorizationOnlyForTheSameOrigin() async throws {
    let cdn = try TestRegistryServer(); defer { cdn.close() }
    cdn.serve { _ in .data(200, [:], Data("blob".utf8)) }
    let registry = try TestRegistryServer(certificate: cdn.certificate); defer { registry.close() }
    let cdnPort = cdn.port
    registry.serve { request in
        if request.method == "HEAD" { return .data(401, ["WWW-Authenticate": "Basic realm=\"r\""], Data()) }
        if request.path.hasSuffix("/manifests/v1") { return .data(307, ["Location": "/v2/public/app/manifests/real"], Data()) }
        if request.path.hasSuffix("/manifests/real") { return .data(200, [:], manifestBody) }
        return .data(302, ["Location": "https://127.0.0.1:\(cdnPort)/blob?sig=1"], Data())
    }
    let client = RegistryHTTPClient(pinnedLeafSHA256: registry.leafSHA256)
    let login = RegistryCredential(id: "l", registry: registry.host, username: "u", secret: Data("p".utf8))
    let response = try await client.fetchManifest(reference: try reference(registry), selector: "v1",
                                                  credential: login, maximumBytes: 1_024)
    #expect(response.data == manifestBody)
    #expect(response.finalURL.path == "/v2/public/app/manifests/real")
    let gets = registry.requests.filter { $0.method == "GET" }
    #expect(gets.count == 2 && gets.allSatisfy { $0.authorization?.hasPrefix("Basic ") == true })

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06c-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let output = root.appendingPathComponent("blob")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let descriptor = OCIDescriptor(mediaType: "application/octet-stream",
                                   digest: "sha256:" + String(repeating: "a", count: 64), size: 4)
    try await client.fetchBlob(reference: try reference(registry), descriptor: descriptor, credential: login,
                               to: output, maximumBytes: 10)
    #expect(try Data(contentsOf: output) == Data("blob".utf8))
    #expect(cdn.requests.count == 1 && cdn.requests[0].authorization == nil)
    #expect(cdn.requests[0].query["sig"] == "1")
}

@Test func aRedirectToHTTPIsRefused() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { request in
        request.method == "HEAD" ? .data(200, [:], Data()) : .data(302, ["Location": "http://localhost:1/x"], Data())
    }
    await #expect(throws: ImageError.insecureRedirect) {
        _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server))
    }
}

@Test func aRedirectLoopStops() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { request in
        request.method == "HEAD" ? .data(200, [:], Data()) : .data(302, ["Location": request.path], Data())
    }
    let error = await transportError {
        _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server))
    }
    #expect(error == .tooManyRedirects)
    #expect(server.requests.filter { $0.method == "GET" }.count == RegistryHTTPClient.maximumRedirects + 1)
}

// MARK: Limits, truncation, timeout

@Test func aDeclaredLengthOverTheLimitIsRefusedUnread() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    let large = Data(repeating: 0x20, count: 4 << 20)
    server.serve { request in request.method == "HEAD" ? .data(200, [:], Data()) : .data(200, [:], large) }
    await #expect(throws: ImageError.responseTooLarge) {
        _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server))
    }
}

@Test func aStreamedBodyStopsAtTheLimit() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { request in request.method == "HEAD" ? .data(200, [:], Data()) : .stream(200, pieces: 1024) }
    await #expect(throws: ImageError.responseTooLarge) {
        _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server),
                            maximumBytes: 1 << 20)
    }
    // 1 MiB, plus what was in flight; not 64 MiB.
    #expect(server.bytesSent < 8 << 20, "sent \(server.bytesSent)")

    // A streamed blob stops the same way.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06c-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let descriptor = OCIDescriptor(mediaType: "application/octet-stream",
                                   digest: "sha256:" + String(repeating: "b", count: 64), size: 1)
    await #expect(throws: ImageError.responseTooLarge) {
        try await RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256).fetchBlob(
            reference: try reference(server), descriptor: descriptor, credential: nil,
            to: root.appendingPathComponent("blob"), maximumBytes: 1 << 20)
    }
}

@Test func aChunkedBlobUnderTheLimitIsWrittenOwnerOnly() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { request in request.method == "HEAD" ? .data(200, [:], Data()) : .stream(200, pieces: 4) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06c-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let output = root.appendingPathComponent("blob")
    let descriptor = OCIDescriptor(mediaType: "application/octet-stream",
                                   digest: "sha256:" + String(repeating: "c", count: 64), size: 1)
    try await RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256).fetchBlob(
        reference: try reference(server), descriptor: descriptor, credential: nil, to: output, maximumBytes: 1 << 20)
    #expect(try Data(contentsOf: output) == Data(repeating: 0x20, count: 4 * 64 * 1024))
    let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
}

@Test func aTruncatedBodyIsAnError() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { request in
        request.method == "HEAD" ? .data(200, [:], Data()) : .truncate(declared: 100, sent: Data("{\"a\":".utf8))
    }
    let error = await transportError {
        _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256), try reference(server))
    }
    #expect(error == .truncated)
}

@Test func aRegistryThatStopsSendingTimesOut() async throws {
    let server = try TestRegistryServer(); defer { server.close() }
    server.serve { request in request.method == "HEAD" ? .data(200, [:], Data()) : .stall }
    let client = RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256, additionalTrustRoots: [],
                                    connectTimeout: .seconds(5), idleTimeout: .milliseconds(500))
    let started = Date()
    let error = await transportError { _ = try await fetch(client, try reference(server)) }
    #expect(error == .timeout)
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test func nothingListeningIsAConnectionError() async throws {
    let server = try TestRegistryServer()
    let port = server.port
    server.close()
    let error = await transportError {
        _ = try await fetch(RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256),
                            try OCIReference.parse("localhost:\(port)/public/app:v1"))
    }
    guard case .connect = error else { Issue.record("\(String(describing: error))"); return }
}

@Test func transportErrorsReadAsOneLine() {
    for error in [RegistryTransportError.connect("refused"), .tls("handshake"), .timeout, .truncated,
                  .malformedResponse, .tooManyRedirects, .notHTTPS] {
        #expect(!error.description.contains("\n") && error.description.hasPrefix("registry "))
    }
    #expect(RegistryTransportError.timeout.description == "registry stopped sending for 60 seconds")
    // The API names them as macOS names a URLError.
    #expect(ImageControlRoutes.errorCode(RegistryTransportError.tls("x")) == "REGISTRY_ERROR")
    #expect(ImageControlRoutes.errorCode(RegistryTransportError.timeout) == "REGISTRY_ERROR")
}
#endif
