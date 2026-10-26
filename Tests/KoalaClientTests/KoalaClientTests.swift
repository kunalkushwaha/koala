import KoalaSystem
import Foundation
import KoalaAPI
import Testing
@testable import KoalaClient

private func privateDirectory() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/kc-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

/// A raw Unix-socket server answering one scripted reply per connection.
private final class ScriptedServer: @unchecked Sendable {
    let socket: URL
    private let listener: Int32
    private let lock = NSLock()
    private var requests: [String] = []
    var received: [String] { lock.withLock { requests } }

    init(directory: URL, replies: [(Data, Bool)]) throws {
        socket = directory.appendingPathComponent("api.sock")
        let descriptor = LibC.socket(AF_UNIX, LibC.streamSocket, 0)
        listener = descriptor
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socket.path.utf8)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
                for (index, byte) in bytes.enumerated() { target[index] = byte }
                target[bytes.count] = 0
            }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(bound == 0 && listen(descriptor, 8) == 0)
        Thread.detachNewThread { [self] in
            let listener = descriptor
            for (reply, hold) in replies {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                var request = [UInt8](repeating: 0, count: 65_536)
                let count = read(client, &request, request.count)
                lock.withLock { requests.append(String(decoding: request.prefix(max(count, 0)), as: UTF8.self)) }
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                if hold { Thread.sleep(forTimeInterval: 2) }
                close(client)
            }
        }
    }

    deinit { close(listener) }
}

private func http(_ status: String, _ body: String, extra: String = "") -> Data {
    Data("HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nContent-Type: application/json\r\n\(extra)\r\n\(body)".utf8)
}

private func client(_ socket: URL, timeout: Int64 = 2_000) -> KoalaClient {
    KoalaClient(configuration: KoalaClientConfiguration(
        socket: socket, connectTimeout: .seconds(2), requestTimeout: .milliseconds(timeout)))
}

@Test func untrustedTextCannotDriveTheTerminal() {
    #expect(TerminalText.escape("vm\u{1B}[2Jx") == "vm\\u{1b}[2Jx")
    #expect(TerminalText.escape("a\u{202E}b\u{9B}c\u{7F}") == "a\\u{202e}b\\u{9b}c\\u{7f}")
    #expect(TerminalText.escape("名前-ok") == "名前-ok")
    #expect(TerminalText.escape(bytes: Data([0x61, 0xFF, 0x62])) == "a\\u{fffd}b")
}

@Test func namesResolveToOneStableIdentity() {
    let vms = [(id: "1", name: "dev"), (id: "2", name: "dev"), (id: "3", name: "other"), (id: "dev2", name: "3")]
    #expect(NameResolution.resolve("3", among: vms) == .resolved("3"))
    #expect(NameResolution.resolve("other", among: vms) == .resolved("3"))
    #expect(NameResolution.resolve("dev", among: vms) == .ambiguous(["1", "2"]))
    #expect(NameResolution.resolve("missing", among: vms) == .notFound)
}

@Test func argumentsAreStrict() throws {
    let parsed = try CLIArguments.parse(["--json", "start", "dev", "--wait", "--timeout", "30"])
    #expect(parsed.verb == "start" && parsed.arguments == ["dev"] && parsed.json && parsed.wait
            && parsed.timeoutSeconds == 30)
    for bad in [["start"], ["start", "a", "b"], ["create"], ["list", "x"], ["bogus"],
                ["start", "a", "--unknown"], ["--timeout", "0", "list"]] {
        #expect(throws: CLIUsageError.self, "\(bad)") { _ = try CLIArguments.parse(bad) }
    }
    #expect(try CLIArguments.parse(["create", "-f", "vm.json"]).file == "vm.json")
}

@Test func socketIdentityFailsClosed() throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let server = try ScriptedServer(directory: directory, replies: [])
    try KoalaClient.verifySocket(server.socket)
    // A regular file, a link to the socket and a group-readable directory.
    let file = directory.appendingPathComponent("file.sock")
    FileManager.default.createFile(atPath: file.path, contents: Data())
    #expect(throws: KoalaClientError.self) { try KoalaClient.verifySocket(file) }
    let link = directory.appendingPathComponent("link.sock")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: server.socket)
    #expect(throws: KoalaClientError.self) { try KoalaClient.verifySocket(link) }
    chmod(directory.path, 0o750)
    #expect(throws: KoalaClientError.self) { try KoalaClient.verifySocket(server.socket) }
    chmod(directory.path, 0o700)
    #expect(throws: KoalaClientError.unavailable("no manager socket at \(directory.path)/absent.sock")) {
        try KoalaClient.verifySocket(directory.appendingPathComponent("absent.sock"))
    }
}

/// L07G5: found by the runtime-update journey (test-l07g5.sh). An upgrade asks
/// a manager that has already stopped: its socket file remains, nothing
/// listens. The request is refused as unavailable, and no promise is left
/// pending (NIO traps on that in debug builds: the CLI crashed).
@Test func aStaleSocketIsUnavailableAndLeavesNothingPending() async throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("manager.sock")
    let fd = socket(AF_UNIX, LibC.streamSocket, 0)
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in path.path.utf8.enumerated() { buffer[index] = byte }
    }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    #expect(bound == 0)
    close(fd)  // the file stays; nothing listens
    chmod(path.path, 0o600)
    for _ in 0..<3 {
        await #expect(throws: KoalaClientError.self) {
            _ = try await client(path).send(method: "GET", path: "/v1/system")
        }
        // L08A: the attach path too (W09A1 on Linux: a manager restarted
        // mid-stream; the reattach found its socket stale and the CLI trapped).
        await #expect(throws: AttachError.self) {
            _ = try await client(path).attach(executionID: "e1", runID: "r1", write: false)
        }
    }
}

@Test func responsesAreBoundedAndFailClosed() async throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let bigHeader = "X-Fill: " + String(repeating: "a", count: 70_000) + "\r\n"
    let server = try ScriptedServer(directory: directory, replies: [
        (http("200 OK", "{}", extra: bigHeader), false),
        (Data("HTTP/1.1 200 OK\r\nContent-Length: 5000000\r\n\r\n".utf8), false),
        (Data("HTTP/1.1 2xx Nope\r\n\r\n".utf8), false),
        (Data(), false),
        (Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n{\"a\"".utf8), false),
        (http("409 Conflict", #"{"error":{"code":"INVALID_STATE","message":"no","retryable":false,"requestId":"r1","details":{"pointer":"/mode"}}}"#), false),
        (http("200 OK", #"{"ok":true}"#), false),
        (Data(), true),
    ])
    let koala = client(server.socket, timeout: 500)
    func failure(_ body: () async throws -> Void) async -> KoalaClientError? {
        do { try await body(); return nil } catch let error as KoalaClientError { return error }
        catch { return .malformedResponse("\(error)") }
    }
    let header = await failure { _ = try await koala.send(method: "GET", path: "/v1/system") }
    #expect(header == .responseTooLarge || { if case .malformedResponse = header { true } else { false } }())
    #expect(await failure { _ = try await koala.send(method: "GET", path: "/v1/system") } == .responseTooLarge)
    let status = await failure { _ = try await koala.send(method: "GET", path: "/v1/system") }
    #expect({ if case .malformedResponse = status { true } else { false } }(), "\(String(describing: status))")
    let lost = await failure { _ = try await koala.send(method: "POST", path: "/v1/vms", body: Data("{}".utf8)) }
    #expect({ if case .uncertain = lost { true } else { false } }(), "\(String(describing: lost))")
    let partial = await failure { _ = try await koala.send(method: "GET", path: "/v1/system") }
    #expect({ if case .malformedResponse = partial { true } else { false } }(), "\(String(describing: partial))")
    let api = await failure { _ = try await koala.call(method: "POST", path: "/v1/vms/x/start") }
    #expect(api == .api(status: 409, code: "INVALID_STATE", message: "no", retryable: false,
                        requestID: "r1", details: ["pointer": "/mode"]))
    let ok = try await koala.call(method: "GET", path: "/v1/system").json()
    #expect(ok["ok"] as? Bool == true)
    #expect(server.received.last?.contains("Connection: close") == true)
    // A server that never answers is cut off at the request timeout.
    #expect(await failure { _ = try await koala.send(method: "GET", path: "/v1/system") } == .timeout)
}

@Test func theRealServerAnswersThroughPeerUIDService() async throws {
    let directory = try privateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("manager.sock")
    let server = LocalAPIServer(socketURL: socket, router: APIRouter(routes: [
        APIRoute(method: "GET", pathPattern: "/v1/system") { request in
            .json(status: 200, ["serverBuild": "test"], headers: ["X-Request-ID": request.requestID])
        },
    ]))
    try server.start()
    defer { server.stop() }
    let info = try await client(socket).system()
    #expect(info["serverBuild"] as? String == "test")
    #expect(KoalaPaths.defaultSocket.path.hasSuffix("/koala/manager.sock"))
}

