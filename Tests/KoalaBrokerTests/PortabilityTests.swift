import Foundation
@testable import KoalaBroker
import KoalaSystem
import Testing
#if !canImport(Darwin)
import _CryptoExtras
#endif

// L01B3: the broker on Linux. Descriptor passing and closed peers behave as on
// macOS; upstream access and the credential store refuse until L06.

private func streamPair() throws -> (Int32, Int32) {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, LibC.streamSocket, 0, &pair) == 0)
    return (pair[0], pair[1])
}

/// A descriptor sent with `sendWithDescriptor` arrives usable, through the
/// host's own control-message layout.
@Test func aPassedDescriptorArrivesAndWorks() throws {
    let (sender, receiver) = try streamPair()
    defer { LibC.close(sender); LibC.close(receiver) }
    var pipeFDs: [Int32] = [-1, -1]
    #expect(pipe(&pipeFDs) == 0)
    defer { LibC.close(pipeFDs[0]) }
    #expect(sendWithDescriptor(sender, Array("hello".utf8), descriptor: pipeFDs[1]))
    LibC.close(pipeFDs[1])
    let received = try #require(receiveWithDescriptor(receiver, capacity: 64))
    #expect(received.bytes == Array("hello".utf8))
    let passed = try #require(received.descriptor)
    #expect(fcntl(passed, F_GETFD) & FD_CLOEXEC != 0)
    #expect(writeAll(passed, Array("through".utf8)))
    LibC.close(passed)
    var buffer = [UInt8](repeating: 0, count: 16)
    let count = LibC.read(pipeFDs[0], &buffer, buffer.count)
    #expect(Array(buffer.prefix(max(0, count))) == Array("through".utf8))
    // No descriptor: bytes only.
    #expect(sendWithDescriptor(sender, Array("plain".utf8), descriptor: nil))
    let plain = try #require(receiveWithDescriptor(receiver, capacity: 64))
    #expect(plain.bytes == Array("plain".utf8) && plain.descriptor == nil)
}

/// Writing to a socket whose peer has gone fails instead of killing the
/// process with SIGPIPE (SO_NOSIGPIPE on Darwin, MSG_NOSIGNAL on Linux).
@Test func aClosedPeerFailsTheWriteWithoutSIGPIPE() throws {
    let (sender, receiver) = try streamPair()
    defer { LibC.close(sender) }
    setTimeouts(sender, seconds: 2)
    LibC.close(receiver)
    #expect(!writeAll(sender, Array(repeating: 0x41, count: 1 << 16)))
    #expect(!sendWithDescriptor(sender, Array("x".utf8), descriptor: nil))
}

#if !canImport(Darwin)
private func policy(_ auth: [String: Any], origin: String = "https://api.example.com") throws -> BrokerPolicy {
    try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 1, "name": "p", "upstream": ["origin": origin], "auth": auth,
        "rules": [["method": "GET", "path": "/v1/models"]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ] as [String: Any]))
}

/// L01B3: the relay answers the guest 501 and makes no upstream request.
@Test func linuxUpstreamRelayRefusesWithoutARequest() throws {
    let (brokerSide, guestSide) = try streamPair()
    defer { LibC.close(guestSide) }
    let policy = try policy(["scheme": "bearer", "credential": "c"])
    let matched = try policy.match(method: "GET", target: "/v1/models", headers: [])
    let request = GuestRequest(method: "GET", target: "/v1/models", headers: [], body: [])
    let connection = Connection(fd: brokerSide, policy: "p")
    defer { connection.close() }
    let relay = UpstreamRelay(connection: connection, policy: policy, credential: try BrokerCredential(Array("secret-value-1".utf8)),
                              limits: policy.perVM, matched: matched, request: request)
    let result = relay.run()
    #expect(result.status == 501 && result.outcome == "unsupported_host" && result.upstreamMs == nil)
    var buffer = [UInt8](repeating: 0, count: 1024)
    let count = LibC.read(guestSide, &buffer, buffer.count)
    let response = String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)
    #expect(response.hasPrefix("HTTP/1.1 501 Not Implemented\r\n"))
    #expect(response.contains(#""code":"unsupported_host""#) && !response.contains("secret-value-1"))
}

/// L01B3: minting a GitHub App token makes no request, so it fails closed.
@Test func linuxGitHubAppMintFailsClosed() throws {
    let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
    let stored = try GitHubAppKey.normalize(Array(Data(key.derRepresentation).base64EncodedString().utf8))
    let policy = try policy(["scheme": "github-app", "credential": "gh", "appId": "123456", "installationId": 789],
                            origin: "https://api.github.com")
    guard case .githubApp(let app) = policy.scheme else { Issue.record("not a github-app policy"); return }
    #expect(throws: MintFailure(status: 0, reason: "upstream_error")) {
        _ = try GitHubAppMinter.mint(policy: policy, app: app, key: try BrokerCredential(stored), now: 1_800_000_000)
    }
}

/// L01B3, L06D3a: without a configured store (no `--credentials`; this test
/// process never configures one), broker-credential calls refuse and say why.
@Test func linuxBrokerCredentialStoreRefuses() {
    let expected = PolicyError("credential c: no credential store on this host (brokerCredentials is not configured)")
    #expect(throws: expected) { _ = try BrokerCredential.load(name: "c", keychain: nil) }
    #expect(throws: expected) { try BrokerCredential.store(name: "c", value: Array("value-123".utf8), keychain: nil) }
    #expect(throws: expected) { _ = try BrokerCredential.delete(name: "c", keychain: nil) }
    #expect(throws: expected) { _ = try BrokerCredential.exists(name: "c", keychain: nil) }
}
#endif
