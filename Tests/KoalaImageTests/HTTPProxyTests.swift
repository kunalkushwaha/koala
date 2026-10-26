// L06G2: the HTTPS proxy for the Linux HTTP clients: the environment's
// settings, NO_PROXY, and a real CONNECT proxy in front of a real registry.
#if !canImport(Darwin)
import Foundation
import KoalaHTTPClient
import KoalaTestSupport
import NIOCore
import Testing
@_spi(Testing) @testable import KoalaImage

@Test func proxySettingsComeFromTheEnvironment() throws {
    #expect(try HTTPProxy.from([:]) == nil)
    let proxy = try #require(try HTTPProxy.from(["https_proxy": "http://user:p%40ss@proxy.example:3128",
                                                 "NO_PROXY": "internal.example, .corp.example,localhost"]))
    #expect(proxy.host == "proxy.example" && proxy.port == 3128)
    #expect(proxy.authorization == "Basic " + Data("user:p@ss".utf8).base64EncodedString())
    #expect(proxy.applies(to: "ghcr.io") && proxy.applies(to: "registry-1.docker.io"))
    for direct in ["internal.example", "a.internal.example", "x.corp.example", "corp.example", "LOCALHOST"] {
        #expect(!proxy.applies(to: direct), "\(direct)")
    }
    #expect(!(try HTTPProxy(url: "proxy:8080", bypass: ["*"])).applies(to: "ghcr.io"))
    #expect(try HTTPProxy(url: "proxy:8080").port == 8080)
    for bad in ["https://proxy:443", "socks5://proxy:1080", "http://proxy:3128/path"] {
        #expect(throws: HTTPProxy.Failure.self, "\(bad)") { _ = try HTTPProxy.from(["HTTPS_PROXY": bad]) }
    }
}

private func withProxy<T>(_ value: String?, noProxy: String? = nil, _ body: () async throws -> T) async rethrows -> T {
    if let value { setenv("HTTPS_PROXY", value, 1) } else { unsetenv("HTTPS_PROXY") }
    if let noProxy { setenv("NO_PROXY", noProxy, 1) } else { unsetenv("NO_PROXY") }
    defer { unsetenv("HTTPS_PROXY"); unsetenv("NO_PROXY") }
    return try await body()
}

private func registry() throws -> TestHTTPServer {
    let server = try TestHTTPServer()
    server.serve { request in
        request.method == "HEAD" ? .data(200, [:], Data()) : .data(200, ["Content-Type": "application/json"], Data("{}".utf8))
    }
    return server
}

private func fetch(_ server: TestHTTPServer) async throws -> RegistryResponse {
    try await RegistryHTTPClient(pinnedLeafSHA256: server.leafSHA256).fetchManifest(
        reference: try OCIReference.parse("\(server.host)/public/app:v1"), selector: "v1", credential: nil, maximumBytes: 1024)
}

@Test func registryRequestsGoThroughTheProxy() async throws {
    let server = try registry(); defer { server.close() }
    let proxy = try TestConnectProxy(); defer { proxy.close() }
    let response = try await withProxy(proxy.url) { try await fetch(server) }
    #expect(response.data == Data("{}".utf8))
    // The probe and the fetch, each through its own tunnel; the pin still holds end to end.
    #expect(proxy.tunnels == Array(repeating: .init(target: server.host, authorization: nil), count: 2))

    // NO_PROXY: straight to the registry.
    _ = try await withProxy(proxy.url, noProxy: "localhost") { try await fetch(server) }
    #expect(proxy.tunnels.count == 2)
}

@Test func aProxyLoginIsSentAndARefusalIsAConnectionError() async throws {
    let server = try registry(); defer { server.close() }
    let login = "Basic " + Data("koala:s3cret".utf8).base64EncodedString()
    let proxy = try TestConnectProxy(requiredAuthorization: login); defer { proxy.close() }
    _ = try await withProxy("http://koala:s3cret@127.0.0.1:\(proxy.port)") { try await fetch(server) }
    #expect(proxy.tunnels.allSatisfy { $0.authorization == login })
    await #expect(throws: RegistryTransportError.connect("the proxy refused the tunnel (407)")) {
        _ = try await withProxy(proxy.url) { try await fetch(server) }
    }
    let refusing = try TestConnectProxy(refuseWith: 403); defer { refusing.close() }
    await #expect(throws: RegistryTransportError.connect("the proxy refused the tunnel (403)")) {
        _ = try await withProxy(refusing.url) { try await fetch(server) }
    }
    #expect(server.requests.count == 2, "only the logged-in run reached the registry")
}
#endif
