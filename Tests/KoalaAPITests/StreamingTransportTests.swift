import Darwin
import Foundation
import NIOCore
import Testing
@testable import KoalaAPI

// W08B1: chunked streaming responses over the real Unix-socket server.

private final class CountingStream: APIResponseStream, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [Data]
    private let endless: Data?
    private(set) var produced = 0
    private(set) var cancelled = false

    init(chunks: [Data], endless: Data? = nil) { remaining = chunks; self.endless = endless }

    func next() async throws -> Data? {
        lock.withLock {
            produced += 1
            if !remaining.isEmpty { return remaining.removeFirst() }
            return endless
        }
    }
    func cancel() async { lock.withLock { cancelled = true } }
    var state: (Int, Bool) { lock.withLock { (produced, cancelled) } }
}

private func connect(_ path: String, receiveTimeout: Int = 2) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    var timeout = timeval(tv_sec: receiveTimeout, tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    // A tiny receive buffer makes a stalled reader stall the writer quickly.
    var small: Int32 = 4_096
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
            target.initialize(repeating: 0, count: 104)
            for (index, byte) in path.utf8.enumerated() { target[index] = byte }
        }
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { close(descriptor); throw POSIXError(.ECONNREFUSED) }
    return descriptor
}

private func readAll(_ descriptor: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = read(descriptor, &buffer, buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer[0..<count])
    }
    return data
}

/// Decodes a chunked body; nil if the framing is wrong or unterminated.
private func dechunk(_ body: Data) -> Data? {
    var bytes = [UInt8](body)
    var output = Data()
    while true {
        guard let line = bytes.firstIndex(of: 0x0d), line + 1 < bytes.count, bytes[line + 1] == 0x0a,
              let size = Int(String(decoding: bytes[0..<line], as: UTF8.self), radix: 16) else { return nil }
        bytes.removeFirst(line + 2)
        if size == 0 { return bytes.starts(with: [0x0d, 0x0a]) ? output : nil }
        guard bytes.count >= size + 2 else { return nil }
        output.append(contentsOf: bytes[0..<size])
        bytes.removeFirst(size + 2)
    }
}

private func server(_ stream: @escaping @Sendable () -> CountingStream, deadline: TimeAmount = .seconds(30))
    throws -> (LocalAPIServer, URL) {
    let root = URL(fileURLWithPath: "/tmp/kst-\(UUID().uuidString.prefix(8).lowercased())")
    let socket = root.appendingPathComponent("api.sock")
    let server = LocalAPIServer(
        socketURL: socket,
        router: APIRouter(routes: [APIRoute(method: "GET", pathPattern: "/v1/stream") { _ in
            APIResponse(status: 200, headers: ["Content-Type": "application/x-ndjson"], stream: stream())
        }]),
        streamWriteDeadline: deadline)
    try server.start()
    return (server, root)
}

@Test func streamedBodiesAreChunkedAndComplete() throws {
    let chunks = (0..<50).map { Data("line \($0) \(String(repeating: "x", count: $0 * 100))\n".utf8) }
    let source = CountingStream(chunks: chunks)
    let (api, root) = try server { source }
    defer { api.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connect(root.appendingPathComponent("api.sock").path)
    defer { close(descriptor) }
    let request = Array("GET /v1/stream HTTP/1.1\r\nHost: koala\r\n\r\n".utf8)
    _ = request.withUnsafeBytes { write(descriptor, $0.baseAddress, request.count) }
    let response = readAll(descriptor)
    guard let split = response.range(of: Data("\r\n\r\n".utf8)) else { Issue.record("no head"); return }
    let head = String(decoding: response[..<split.lowerBound], as: UTF8.self).lowercased()
    #expect(head.hasPrefix("http/1.1 200") && head.contains("transfer-encoding: chunked"))
    #expect(!head.contains("content-length"))
    #expect(dechunk(response[split.upperBound...]) == chunks.reduce(Data(), +))
}

@Test func aStalledReaderHoldsOneChunkAndIsClosedAtTheDeadline() async throws {
    let source = CountingStream(chunks: [], endless: Data(repeating: 0x61, count: 64 << 10))
    let (api, root) = try server({ source }, deadline: .milliseconds(300))
    defer { api.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connect(root.appendingPathComponent("api.sock").path)
    defer { close(descriptor) }
    let request = Array("GET /v1/stream HTTP/1.1\r\nHost: koala\r\n\r\n".utf8)
    _ = request.withUnsafeBytes { write(descriptor, $0.baseAddress, request.count) }
    // The reader never reads. The writer stalls on the socket buffer and
    // stops asking for chunks, then the deadline closes the connection.
    try await Task.sleep(for: .seconds(1))
    let (produced, cancelled) = source.state
    #expect(cancelled, "the stalled stream was cancelled")
    #expect(produced < 64, "only a bounded number of chunks were produced: \(produced)")
    try await Task.sleep(for: .milliseconds(300))
    #expect(source.state.0 == produced, "no chunk is produced after the close")
}

@Test func aPeerThatLeavesCancelsTheStream() async throws {
    let source = CountingStream(chunks: [], endless: Data("tick\n".utf8))
    let (api, root) = try server { source }
    defer { api.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connect(root.appendingPathComponent("api.sock").path)
    let request = Array("GET /v1/stream HTTP/1.1\r\nHost: koala\r\n\r\n".utf8)
    _ = request.withUnsafeBytes { write(descriptor, $0.baseAddress, request.count) }
    var buffer = [UInt8](repeating: 0, count: 1_024)
    _ = read(descriptor, &buffer, buffer.count)
    close(descriptor)
    for _ in 0..<100 where !source.state.1 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(source.state.1, "closing the socket cancelled the stream")
}
