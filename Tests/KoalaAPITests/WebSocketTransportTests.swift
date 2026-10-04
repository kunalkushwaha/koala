import Darwin
import Foundation
import Testing
@testable import KoalaAPI

private actor TestWebSocketSession: LocalWebSocketSession {
    private(set) var detachedCount = 0
    func attached() async throws -> LocalWebSocketOutbound {
        .text(Data("{\"type\":\"attached\"}".utf8))
    }
    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        switch message {
        case .binary(let data): [.binary(data)]
        case .text(let data): [.text(data)]
        }
    }
    func poll() async throws -> [LocalWebSocketOutbound] { [] }
    func detach() async { detachedCount += 1 }
}

private actor FloodingWebSocketSession: LocalWebSocketSession {
    private(set) var detachedCount = 0
    func attached() async throws -> LocalWebSocketOutbound {
        .text(Data("{\"type\":\"attached\"}".utf8))
    }
    func receive(_ message: LocalWebSocketInbound) async throws
        -> [LocalWebSocketOutbound] { [] }
    func poll() async throws -> [LocalWebSocketOutbound] {
        [.binary(Data(repeating: 0x5a, count: 64 << 10))]
    }
    func detach() async { detachedCount += 1 }
}

private struct FloodingWebSocketAttacher: LocalWebSocketAttaching {
    let session: FloodingWebSocketSession
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        .accepted(session)
    }
}

private actor DelayedAttachState {
    private(set) var started = false
    func markStarted() { started = true }
}

private struct DelayedWebSocketAttacher: LocalWebSocketAttaching {
    let session: TestWebSocketSession
    let state: DelayedAttachState
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        await state.markStarted()
        try? await Task.sleep(for: .milliseconds(100))
        return .accepted(session)
    }
}

private struct TestWebSocketAttacher: LocalWebSocketAttaching {
    let session: TestWebSocketSession
    let reject: Bool
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        guard !reject, request.query["runId"] == "run-1",
              request.query["write"] == "true" else {
            return .rejected(.failure(
                status: 409, code: "STALE_RUN", message: "stale",
                retryable: false, requestID: request.requestID))
        }
        return .accepted(session)
    }
}

private func connectUnix(_ path: String) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
        socklen_t(MemoryLayout.size(ofValue: timeout)))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes = Array(path.utf8)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
            target.initialize(repeating: 0, count: 104)
            for (index, byte) in bytes.enumerated() { target[index] = byte }
        }
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { Darwin.close(descriptor); throw POSIXError(.ECONNREFUSED) }
    return descriptor
}

private func sendAll(_ bytes: [UInt8], _ descriptor: Int32) throws {
    var offset = 0
    while offset < bytes.count {
        let count = bytes.withUnsafeBytes {
            Darwin.write(descriptor, $0.baseAddress!.advanced(by: offset), bytes.count - offset)
        }
        guard count > 0 else { throw POSIXError(.EIO) }
        offset += count
    }
}

private func readUntil(_ marker: [UInt8], _ descriptor: Int32) throws -> [UInt8] {
    var result: [UInt8] = []
    var byte: UInt8 = 0
    while result.count < 70_000 {
        guard Darwin.read(descriptor, &byte, 1) == 1 else { throw POSIXError(.EIO) }
        result.append(byte)
        if result.suffix(marker.count).elementsEqual(marker) { return result }
    }
    throw POSIXError(.EOVERFLOW)
}

private func readExactly(_ count: Int, _ descriptor: Int32) throws -> [UInt8] {
    var result = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
        let received = result.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress!.advanced(by: offset), count - offset)
        }
        guard received > 0 else { throw POSIXError(.EIO) }
        offset += received
    }
    return result
}

private func readServerFrame(_ descriptor: Int32) throws -> (UInt8, [UInt8]) {
    let head = try readExactly(2, descriptor)
    var length = Int(head[1] & 0x7f)
    if length == 126 {
        let extended = try readExactly(2, descriptor)
        length = (Int(extended[0]) << 8) | Int(extended[1])
    }
    #expect(head[1] & 0x80 == 0)
    return (head[0] & 0x0f, try readExactly(length, descriptor))
}

private func maskedFrame(
    opcode: UInt8, payload: [UInt8], final: Bool = true
) -> [UInt8] {
    let mask: [UInt8] = [1, 2, 3, 4]
    var frame: [UInt8] = [(final ? 0x80 : 0) | opcode]
    if payload.count < 126 {
        frame.append(0x80 | UInt8(payload.count))
    } else if payload.count <= Int(UInt16.max) {
        frame += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count)]
    } else {
        frame += [0x80 | 127]
        frame += (0..<8).map {
            UInt8(truncatingIfNeeded: UInt64(payload.count) >> UInt64((7 - $0) * 8))
        }
    }
    frame += mask
    frame += payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }
    return frame
}

private func rawHandshake(
    _ descriptor: Int32, query: String,
    version: String = "13",
    key: String = "dGhlIHNhbXBsZSBub25jZQ==",
    extraHeaders: [String] = []
) throws -> String {
    let request = ([
        "GET /v1/executions/11111111-1111-1111-1111-111111111111/attach?\(query) HTTP/1.1",
        "Host: koala", "Upgrade: websocket", "Connection: Upgrade",
        "Sec-WebSocket-Version: \(version)", "Sec-WebSocket-Key: \(key)",
    ] + extraHeaders + ["", ""]).joined(separator: "\r\n")
    try sendAll(Array(request.utf8), descriptor)
    return String(
        decoding: try readUntil(Array("\r\n\r\n".utf8), descriptor), as: UTF8.self)
}

private func handshake(_ descriptor: Int32, query: String) throws -> String {
    try rawHandshake(descriptor, query: query)
}

@Test func invalidWebSocketUpgradeHeadersRemainHTTP() throws {
    let root = URL(fileURLWithPath: "/tmp/kw02h-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: TestWebSocketAttacher(
            session: TestWebSocketSession(), reject: false))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    for variant in 0..<3 {
        let descriptor = try connectUnix(socketURL.path)
        let response: String
        switch variant {
        case 0:
            response = try rawHandshake(
                descriptor, query: "runId=run-1&write=true", key: "not-a-key")
        case 1:
            response = try rawHandshake(
                descriptor, query: "runId=run-1&write=true", version: "12")
        default:
            response = try rawHandshake(
                descriptor, query: "runId=run-1&write=true",
                extraHeaders: ["Sec-WebSocket-Protocol: forbidden"])
        }
        #expect(response.hasPrefix("HTTP/1.1 400"))
        #expect(!response.contains("101 Switching Protocols"))
        Darwin.close(descriptor)
    }
}

@Test func webSocketControlAndSizeRulesAreEnforced() throws {
    let root = URL(fileURLWithPath: "/tmp/kw02f-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: TestWebSocketAttacher(
            session: TestWebSocketSession(), reject: false))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }

    var descriptor = try connectUnix(socketURL.path)
    _ = try handshake(descriptor, query: "runId=run-1&write=true")
    _ = try readServerFrame(descriptor)
    try sendAll(maskedFrame(opcode: 9, payload: [7, 8, 9]), descriptor)
    let pong = try readServerFrame(descriptor)
    #expect(pong == (10, [7, 8, 9]))
    Darwin.close(descriptor)

    descriptor = try connectUnix(socketURL.path)
    _ = try handshake(descriptor, query: "runId=run-1&write=true")
    _ = try readServerFrame(descriptor)
    try sendAll([0x82, 0x02, 0, 1], descriptor)
    let maskClose = try readServerFrame(descriptor)
    #expect(maskClose.0 == 8)
    #expect(maskClose.1 == [3, 234])
    Darwin.close(descriptor)

    descriptor = try connectUnix(socketURL.path)
    _ = try handshake(descriptor, query: "runId=run-1&write=true")
    _ = try readServerFrame(descriptor)
    try sendAll(
        maskedFrame(opcode: 2, payload: [UInt8](repeating: 0, count: 65_538)),
        descriptor)
    let sizeClose = try readServerFrame(descriptor)
    #expect(sizeClose.0 == 8)
    #expect(sizeClose.1 == [3, 241])
    Darwin.close(descriptor)
}

@Test func slowWebSocketReaderIsDetachedAfterDeadline() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw02s-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let session = FloodingWebSocketSession()
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: FloodingWebSocketAttacher(session: session))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connectUnix(socketURL.path)
    defer { Darwin.close(descriptor) }
    let receiveBytes = 1024
    _ = withUnsafePointer(to: receiveBytes) {
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, $0,
            socklen_t(MemoryLayout.size(ofValue: receiveBytes)))
    }
    let response = try handshake(descriptor, query: "runId=run-1&write=false")
    #expect(response.hasPrefix("HTTP/1.1 101"))
    try await Task.sleep(for: .seconds(6))
    #expect(await session.detachedCount == 1)
}

@Test func disconnectDuringUpgradeAuthorizationReleasesReservation() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw02d-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let session = TestWebSocketSession()
    let state = DelayedAttachState()
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: DelayedWebSocketAttacher(session: session, state: state))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connectUnix(socketURL.path)
    let request = [
        "GET /v1/executions/11111111-1111-1111-1111-111111111111/attach?runId=run-1&write=false HTTP/1.1",
        "Host: koala", "Upgrade: websocket", "Connection: Upgrade",
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "", "",
    ].joined(separator: "\r\n")
    try sendAll(Array(request.utf8), descriptor)
    for _ in 0..<100 {
        if await state.started { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(await state.started)
    Darwin.close(descriptor)
    try await Task.sleep(for: .milliseconds(250))
    #expect(await session.detachedCount == 1)
}

@Test func serverStopClosesAndDetachesActiveWebSocket() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw02x-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let session = TestWebSocketSession()
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: TestWebSocketAttacher(session: session, reject: false))
    try server.start()
    defer { try? FileManager.default.removeItem(at: root) }
    let descriptor = try connectUnix(socketURL.path)
    defer { Darwin.close(descriptor) }
    _ = try handshake(descriptor, query: "runId=run-1&write=true")
    _ = try readServerFrame(descriptor)
    server.stop()
    var byte: UInt8 = 0
    #expect(Darwin.read(descriptor, &byte, 1) == 0)
    for _ in 0..<100 {
        if await session.detachedCount == 1 { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(await session.detachedCount == 1)
}

@Test func nioUnixWebSocketUpgradeFramesAndDetach() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw02b-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let session = TestWebSocketSession()
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: TestWebSocketAttacher(session: session, reject: false))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connectUnix(socketURL.path)
    defer { Darwin.close(descriptor) }
    let response = try handshake(descriptor, query: "runId=run-1&write=true")
    #expect(response.hasPrefix("HTTP/1.1 101"))
    let attached = try readServerFrame(descriptor)
    #expect(attached.0 == 1)
    #expect(String(decoding: attached.1, as: UTF8.self) == "{\"type\":\"attached\"}")

    try sendAll(maskedFrame(opcode: 2, payload: [0, 4, 5]), descriptor)
    let echoed = try readServerFrame(descriptor)
    #expect(echoed.0 == 2)
    #expect(echoed.1 == [0, 4, 5])
    try sendAll(maskedFrame(opcode: 8, payload: [3, 232]), descriptor)
    let closed = try readServerFrame(descriptor)
    #expect(closed.0 == 8)
}

@Test func rejectedWebSocketAuthorizationStaysHTTP() throws {
    let root = URL(fileURLWithPath: "/tmp/kw02r-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: TestWebSocketAttacher(
            session: TestWebSocketSession(), reject: true))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connectUnix(socketURL.path)
    defer { Darwin.close(descriptor) }
    let response = try handshake(descriptor, query: "runId=old&write=true")
    #expect(response.hasPrefix("HTTP/1.1 409"))
    #expect(!response.contains("101 Switching Protocols"))
}

@Test func malformedWebSocketFramesCloseWithoutAffectingNextSession() throws {
    let root = URL(fileURLWithPath: "/tmp/kw02m-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: TestWebSocketAttacher(
            session: TestWebSocketSession(), reject: false))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }

    var first = try connectUnix(socketURL.path)
    _ = try handshake(first, query: "runId=run-1&write=true")
    _ = try readServerFrame(first)
    var fragmented = maskedFrame(opcode: 2, payload: [0, 1])
    fragmented[0] = 0x02
    try sendAll(fragmented, first)
    let protocolClose = try readServerFrame(first)
    #expect(protocolClose.0 == 8)
    #expect(protocolClose.1 == [3, 234])
    Darwin.close(first)

    first = try connectUnix(socketURL.path)
    defer { Darwin.close(first) }
    let response = try handshake(first, query: "runId=run-1&write=true")
    #expect(response.hasPrefix("HTTP/1.1 101"))
    _ = try readServerFrame(first)
    try sendAll(maskedFrame(opcode: 1, payload: [0xff]), first)
    let utf8Close = try readServerFrame(first)
    #expect(utf8Close.0 == 8)
    #expect(utf8Close.1 == [3, 239])
}

// MARK: Ordering, per-session limits, routing and normal close (W04A2B2)

/// Records messages with jittered processing time; sessions must still see
/// them in arrival order.
private actor OrderingSession: LocalWebSocketSession {
    private(set) var received: [UInt8] = []
    private var pollsAfterFinish = 0
    let finishAfter: Int

    init(finishAfter: Int) { self.finishAfter = finishAfter }

    nonisolated var maximumBinaryFrameBytes: Int { 65_552 }

    func attached() async throws -> LocalWebSocketOutbound { .text(Data(#"{"kind":"attached"}"#.utf8)) }

    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        guard case .binary(let data) = message, let first = data.first else { return [] }
        try await Task.sleep(for: .milliseconds(Int.random(in: 0...15)))
        received.append(first)
        return []
    }

    func poll() async throws -> [LocalWebSocketOutbound] {
        guard received.count >= finishAfter else { return [] }
        pollsAfterFinish += 1
        if pollsAfterFinish == 1 { return [.text(Data(#"{"kind":"completed"}"#.utf8))] }
        throw LocalWebSocketSessionFinished()
    }

    func detach() async {}
}

private struct FixedAttacher: LocalWebSocketAttaching {
    let session: OrderingSession
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult { .accepted(session) }
}

private func transferHandshake(_ descriptor: Int32, path: String) throws -> String {
    let request = [
        "GET \(path) HTTP/1.1", "Host: koala", "Upgrade: websocket", "Connection: Upgrade",
        "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "", "",
    ].joined(separator: "\r\n")
    try sendAll(Array(request.utf8), descriptor)
    return String(decoding: try readUntil(Array("\r\n\r\n".utf8), descriptor), as: UTF8.self)
}

@Test func messagesReachTheSessionInArrivalOrderAndFinishNormally() async throws {
    let root = URL(fileURLWithPath: "/tmp/kw4o-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let session = OrderingSession(finishAfter: 15)
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: RoutingWebSocketAttacher(["v1/file-transfers": FixedAttacher(session: session)]))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    let descriptor = try connectUnix(socketURL.path)
    defer { Darwin.close(descriptor) }
    #expect(try transferHandshake(descriptor, path: "/v1/file-transfers/t1/stream?runId=r")
        .hasPrefix("HTTP/1.1 101"))
    _ = try readServerFrame(descriptor)
    for index in 0..<15 {
        try sendAll(maskedFrame(opcode: 2, payload: [UInt8(index)] + [UInt8](repeating: 1, count: 100)),
                    descriptor)
    }
    let completed = try readServerFrame(descriptor)
    #expect(completed.0 == 1)
    let close = try readServerFrame(descriptor)
    #expect(close.0 == 8 && close.1 == [3, 232], "normal closure after the session finished")
    #expect(await session.received == Array(0..<15))
}

@Test func sessionsDeclareTheirBinaryLimitAndUnknownStreamsAreRefused() throws {
    let root = URL(fileURLWithPath: "/tmp/kw4l-\(UUID().uuidString.prefix(8))")
    let socketURL = root.appendingPathComponent("api.sock")
    let server = LocalAPIServer(
        socketURL: socketURL, router: APIRouter(routes: []),
        webSockets: RoutingWebSocketAttacher([
            "v1/file-transfers": FixedAttacher(session: OrderingSession(finishAfter: 99)),
        ]))
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }

    var descriptor = try connectUnix(socketURL.path)
    _ = try transferHandshake(descriptor, path: "/v1/file-transfers/t1/stream?runId=r")
    _ = try readServerFrame(descriptor)
    try sendAll(maskedFrame(opcode: 2, payload: [UInt8](repeating: 0, count: 65_552)), descriptor)
    try sendAll(maskedFrame(opcode: 2, payload: [UInt8](repeating: 0, count: 65_553)), descriptor)
    let sizeClose = try readServerFrame(descriptor)
    #expect(sizeClose.0 == 8 && sizeClose.1 == [3, 241], "only the frame over the session limit closes")
    Darwin.close(descriptor)

    descriptor = try connectUnix(socketURL.path)
    let refused = try transferHandshake(descriptor, path: "/v1/executions/e1/attach?runId=r&write=false")
    #expect(refused.hasPrefix("HTTP/1.1 404"), "no attacher is routed for executions here")
    Darwin.close(descriptor)

    descriptor = try connectUnix(socketURL.path)
    let other = try transferHandshake(descriptor, path: "/v1/file-transfers/t1/download")
    #expect(!other.hasPrefix("HTTP/1.1 101"), "only the stream path upgrades")
    Darwin.close(descriptor)
}

private actor SlowSession: LocalWebSocketSession {
    private(set) var received: [UInt8] = []
    let pauses: Bool
    let expected: Int
    private var reported = false

    init(pauses: Bool, expected: Int) { self.pauses = pauses; self.expected = expected }

    nonisolated var pausesReadingWhenBusy: Bool { pauses }

    func attached() async throws -> LocalWebSocketOutbound { .text(Data(#"{"kind":"attached"}"#.utf8)) }

    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        guard case .binary(let data) = message, let first = data.first else { return [] }
        try await Task.sleep(for: .milliseconds(10))
        received.append(first)
        return []
    }

    func poll() async throws -> [LocalWebSocketOutbound] {
        guard received.count >= expected else { return [] }
        if reported { throw LocalWebSocketSessionFinished() }
        reported = true
        return [.text(Data(#"{"kind":"completed"}"#.utf8))]
    }

    func detach() async {}
}

private struct SlowAttacher: LocalWebSocketAttaching {
    let session: SlowSession
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult { .accepted(session) }
}

@Test func backpressuredSessionsPauseReadingInsteadOfClosing() async throws {
    for pauses in [true, false] {
        let root = URL(fileURLWithPath: "/tmp/kw4p-\(UUID().uuidString.prefix(8))")
        let socketURL = root.appendingPathComponent("api.sock")
        let session = SlowSession(pauses: pauses, expected: 60)
        let server = LocalAPIServer(
            socketURL: socketURL, router: APIRouter(routes: []),
            webSockets: RoutingWebSocketAttacher(["v1/file-transfers": SlowAttacher(session: session)]))
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let descriptor = try connectUnix(socketURL.path)
        defer { Darwin.close(descriptor) }
        _ = try transferHandshake(descriptor, path: "/v1/file-transfers/t1/stream?runId=r")
        _ = try readServerFrame(descriptor)
        var burst: [UInt8] = []
        for index in 0..<60 { burst += maskedFrame(opcode: 2, payload: [UInt8(index), 0, 0, 0]) }
        try? sendAll(burst, descriptor)
        let next = try readServerFrame(descriptor)
        if pauses {
            #expect(next.0 == 1, "the paused session completes")
            #expect(await session.received == Array(0..<60))
            let close = try readServerFrame(descriptor)
            #expect(close.0 == 8 && close.1 == [3, 232])
        } else {
            #expect(next.0 == 8 && next.1 == [3, 240], "execution streams keep the 1008 bound")
        }
    }
}
