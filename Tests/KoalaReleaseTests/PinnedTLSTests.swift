import CryptoKit
import Foundation
import KoalaImage
import Testing
@testable import KoalaRelease

/// S02A2B3: a real TLS server with a self-signed certificate (openssl and
/// python3 from macOS, in a temporary directory; no keychain is touched).
/// Each client's *first* request streams through `URLSession.bytes(for:)`,
/// which consults only the task-level challenge handler.
private final class TLSServer {
    let root: URL
    let port: Int
    let pin: String
    private let process: Process

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("koala-tls-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                                          "-keyout", root.appendingPathComponent("key.pem").path,
                                          "-out", root.appendingPathComponent("cert.pem").path,
                                          "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"])
        let der = try Self.run("/usr/bin/openssl", ["x509", "-in", root.appendingPathComponent("cert.pem").path,
                                                    "-outform", "der"])
        pin = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        let script = """
            import http.server, ssl, sys
            BODY = b'{"schemaVersion":2}'
            class H(http.server.BaseHTTPRequestHandler):
                def head(self):
                    self.send_response(200)
                    self.send_header("Content-Type", "application/vnd.oci.image.manifest.v1+json")
                    self.send_header("Content-Length", str(len(BODY)))
                    self.end_headers()
                def do_HEAD(self): self.head()
                def do_GET(self):
                    self.head()
                    self.wfile.write(BODY)
                def log_message(self, *a): pass
            s = http.server.HTTPServer(("127.0.0.1", 0), H)
            c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            c.load_cert_chain(sys.argv[1] + "/cert.pem", sys.argv[1] + "/key.pem")
            s.socket = c.wrap_socket(s.socket, server_side=True)
            print(s.server_address[1], flush=True)
            s.serve_forever()
            """
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script, root.path]
        let output = Pipe(); process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        var line = Data()
        while true {
            let byte = output.fileHandleForReading.readData(ofLength: 1)
            guard let first = byte.first else { throw CocoaError(.fileReadUnknown) }
            if first == 0x0a { break }
            line.append(first)
        }
        guard let value = Int(String(decoding: line, as: UTF8.self)) else { throw CocoaError(.fileReadCorruptFile) }
        port = value
    }

    /// MAC03: `waitUntilExit()` here sometimes never returned on macOS after the
    /// server had exited, and the whole suite stopped. The wait is bounded:
    /// it ends when Foundation sees the exit, or `waitpid` does (or finds the
    /// child already reaped), or after 10 seconds.
    func stop() {
        process.terminate()
        let pid = process.processIdentifier
        for _ in 0..<1000 where process.isRunning {
            var status: Int32 = 0
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid || (reaped == -1 && errno == ECHILD) { break }
            usleep(10_000)
        }
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private static func run(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process(); let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return data
    }
}

@Test func releaseClientHonoursThePinOnItsFirstStreamedRequest() async throws {
    let server = try TLSServer(); defer { server.stop() }
    let wrong = String(repeating: "0", count: 64)
    func client(_ pin: String?) -> ReleaseRegistryClient {
        ReleaseRegistryClient(registry: "127.0.0.1:\(server.port)", repository: "koala/runtime",
                              pinnedLeafSHA256: pin)
    }
    #expect(try await client(server.pin).manifest("v1") == Data(#"{"schemaVersion":2}"#.utf8))
    for pin in [wrong, nil] {
        await #expect(throws: ReleaseError.self, "pin \(pin ?? "none")") { _ = try await client(pin).manifest("v1") }
    }
}

@Test func registryClientHonoursThePin() async throws {
    let server = try TLSServer(); defer { server.stop() }
    let reference = try OCIReference.parse("127.0.0.1:\(server.port)/koala/runtime:v1")
    func fetch(_ pin: String?) async throws -> Data {
        try await RegistryHTTPClient(pinnedLeafSHA256: pin)
            .fetchManifest(reference: reference, selector: "v1", credential: nil, maximumBytes: 1 << 20).data
    }
    #expect(try await fetch(server.pin) == Data(#"{"schemaVersion":2}"#.utf8))
    for pin in [String(repeating: "0", count: 64), nil] {
        await #expect(throws: (any Error).self, "pin \(pin ?? "none")") { _ = try await fetch(pin) }
    }
}
