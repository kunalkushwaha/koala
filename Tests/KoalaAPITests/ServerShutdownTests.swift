import Dispatch
import KoalaSystem
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import KoalaAPI

// C02A: stopping servers from every Swift-concurrency thread at once must not
// wait on a callback that needs another default-QoS thread to run.

@Test func concurrentStopsFromEveryCooperativeThreadComplete() throws {
    let root = URL(fileURLWithPath: "/tmp/kc02a-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let count = ProcessInfo.processInfo.activeProcessorCount * 2
    let servers = try (0..<count).map { index in
        let server = LocalAPIServer(socketURL: root.appendingPathComponent("s\(index)/api.sock"),
                                    router: APIRouter(routes: []))
        try server.start()
        return server
    }
    let finished = DispatchSemaphore(value: 0)
    Task.detached {
        await withTaskGroup(of: Void.self) { group in
            for server in servers { group.addTask { server.stop() } }
        }
        finished.signal()
    }
    #expect(finished.wait(timeout: .now() + 60) == .success,
            "\(count) concurrent stops completed without exhausting the default-QoS pool")
    for index in 0..<count {
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("s\(index)/api.sock").path))
    }
}

// MARK: C50 (#450): nothing schedules on the event loops after they stop

private func shutdownConnect(_ path: String) throws -> Int32 {
    let descriptor = socket(AF_UNIX, LibC.streamSocket, 0)
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    setSocketAddressLength(&address)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
            target.initialize(repeating: 0, count: 104)
            for (index, byte) in path.utf8.enumerated() { target[index] = byte }
        }
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            LibC.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { close(descriptor); throw POSIXError(.ECONNREFUSED) }
    return descriptor
}

private func readResponse(_ descriptor: Int32) -> String {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(descriptor, &buffer, buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer[0..<count])
        if data.count > 1 << 20 { break }
    }
    return String(decoding: data, as: UTF8.self)
}

/// The reader thread ends within moments of stderr being restored.
private func blockUntil(_ semaphore: DispatchSemaphore) { semaphore.wait() }

/// What the process writes to stderr while BODY runs (SwiftNIO reports a
/// task scheduled on a stopped loop there). The pipe is drained while BODY
/// runs, and everything is written on to the real stderr afterwards, so the
/// test runner's own lines aren't lost. Callers are serialized (the suite).
private func stderrOf(_ body: () async throws -> Void) async rethrows -> String {
    var ends: [Int32] = [0, 0]
    _ = pipe(&ends)
    final class Sink: @unchecked Sendable { var data = Data() }
    let sink = Sink()
    let drained = DispatchSemaphore(value: 0)
    let reader = ends[0]
    Thread.detachNewThread {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(reader, &buffer, buffer.count)
            if count <= 0 { break }
            sink.data.append(contentsOf: buffer[0..<count])
        }
        drained.signal()
    }
    fflush(stderr)
    let saved = dup(2)
    _ = dup2(ends[1], 2)
    close(ends[1])
    do { try await body() } catch {
        fflush(stderr); _ = dup2(saved, 2); close(saved); blockUntil(drained); close(reader); throw error
    }
    fflush(stderr)
    _ = dup2(saved, 2)
    close(saved)
    blockUntil(drained)
    close(reader)
    _ = sink.data.withUnsafeBytes { write(2, $0.baseAddress, sink.data.count) }
    return String(decoding: sink.data, as: UTF8.self)
}

private final class EndlessStream: APIResponseStream, @unchecked Sendable {
    func next() async throws -> Data? {
        try await Task.sleep(for: .milliseconds(20))
        return Data("tick\n".utf8)
    }
    func cancel() async {}
}

private func shutdownServer(_ routes: [APIRoute]) throws -> (LocalAPIServer, URL) {
    let root = URL(fileURLWithPath: "/tmp/kc50-\(UUID().uuidString.prefix(8).lowercased())")
    let server = LocalAPIServer(
        socketURL: root.appendingPathComponent("api.sock"), router: APIRouter(routes: routes))
    try server.start()
    return (server, root)
}

private func request(_ descriptor: Int32, _ path: String) {
    let bytes = Array("GET \(path) HTTP/1.1\r\nHost: koala\r\n\r\n".utf8)
    _ = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, bytes.count) }
}

private let scheduleWarning = "Cannot schedule tasks on an EventLoop that has already shut down"

@Suite(.serialized) struct ServerStopScheduling {
// A request still being handled when the server stops is answered (within
// the drain), and nothing is scheduled on a stopped loop.
    @Test func aRequestInFlightAtStopIsAnsweredAndNothingSchedulesAfter() async throws {
    let (server, root) = try shutdownServer([APIRoute(method: "GET", pathPattern: "/v1/slow") { _ in
        try? await Task.sleep(for: .milliseconds(300))
        return APIResponse(status: 200, body: Data("{\"ok\":true}".utf8))
    }])
    defer { try? FileManager.default.removeItem(at: root) }
    let descriptor = try shutdownConnect(root.appendingPathComponent("api.sock").path)
    defer { close(descriptor) }
    var answer = ""
    let output = await stderrOf {
        request(descriptor, "/v1/slow")
        try? await Task.sleep(for: .milliseconds(100))
        server.stop()
        answer = readResponse(descriptor)
        try? await Task.sleep(for: .milliseconds(500))
    }
    #expect(answer.hasPrefix("HTTP/1.1 200"), "\(answer)")
    #expect(!output.contains(scheduleWarning), "\(output)")
}

// One that outlasts the drain is ended, and finishing later schedules nothing.
    @Test func aRequestOutlastingTheDrainIsEndedAndSchedulesNothingWhenItFinishes() async throws {
    let (server, root) = try shutdownServer([APIRoute(method: "GET", pathPattern: "/v1/long") { _ in
        try? await Task.sleep(for: .seconds(LocalAPIServer.stopDrainSeconds + 1))
        return APIResponse(status: 200, body: Data("{}".utf8))
    }])
    defer { try? FileManager.default.removeItem(at: root) }
    let descriptor = try shutdownConnect(root.appendingPathComponent("api.sock").path)
    defer { close(descriptor) }
    var answer = ""
    var stopped = Duration.zero
    let output = await stderrOf {
        request(descriptor, "/v1/long")
        try? await Task.sleep(for: .milliseconds(100))
        stopped = ContinuousClock().measure { server.stop() }
        answer = readResponse(descriptor)
        try? await Task.sleep(for: .seconds(2))  // the handler finishes now
    }
    #expect(stopped < .seconds(LocalAPIServer.stopDrainSeconds + 1), "the drain is bounded: \(stopped)")
    #expect(!answer.hasPrefix("HTTP/1.1 200"), "\(answer)")
    #expect(!output.contains(scheduleWarning), "\(output)")
}

// A streamed response still running when the server stops ends with it.
    @Test func aStreamRunningAtStopEndsAndSchedulesNothing() async throws {
    let (server, root) = try shutdownServer([APIRoute(method: "GET", pathPattern: "/v1/stream") { _ in
        APIResponse(status: 200, headers: ["Content-Type": "application/x-ndjson"], stream: EndlessStream())
    }])
    defer { try? FileManager.default.removeItem(at: root) }
    let descriptor = try shutdownConnect(root.appendingPathComponent("api.sock").path)
    defer { close(descriptor) }
    var answer = ""
    var stopped = Duration.zero
    let output = await stderrOf {
        request(descriptor, "/v1/stream")
        try? await Task.sleep(for: .milliseconds(200))
        stopped = ContinuousClock().measure { server.stop() }
        answer = readResponse(descriptor)
        try? await Task.sleep(for: .milliseconds(500))
    }
    #expect(answer.hasPrefix("HTTP/1.1 200") && answer.contains("tick"))
    // A stream isn't a request to drain: the stop doesn't wait for it.
    #expect(stopped < .seconds(1), "\(stopped)")
    #expect(!output.contains(scheduleWarning), "\(output)")
}

// #457 review, B1. In this suite because it captures stderr too: two
// captures at once would each restore the other's pipe.
// Once the gate has closed (the loops may be gone), a wait throws at once
// and registers nothing on the future's loop: a `whenComplete` from off the
// loop, even on a completed future, would `execute` on the dead loop.
    @Test func aWaitAfterTheGateClosedTouchesNothing() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let gate = LoopGate()
    let promise = group.next().makePromise(of: Void.self)
    promise.succeed(())
    try await promise.futureResult.get()
    gate.close()
    try await group.shutdownGracefully()
    let output = await stderrOf {
        await #expect(throws: LoopGate.Stopping.self) { try await gate.wait(promise.futureResult) }
    }
    #expect(!output.contains(scheduleWarning), "\(output)")
    #expect(gate.waitingOnLoops == 0)
}
}

// A server stopped this way starts again and serves.
@Test func aStoppedServerStartsAgain() async throws {
    let (server, root) = try shutdownServer([APIRoute(method: "GET", pathPattern: "/v1/quick") { _ in
        APIResponse(status: 200, body: Data("{}".utf8))
    }])
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    server.stop()
    try server.start()
    let descriptor = try shutdownConnect(root.appendingPathComponent("api.sock").path)
    defer { close(descriptor) }
    request(descriptor, "/v1/quick")
    var buffer = [UInt8](repeating: 0, count: 4096)
    let count = read(descriptor, &buffer, buffer.count)
    #expect(count > 0 && String(decoding: buffer[0..<max(count, 0)], as: UTF8.self).hasPrefix("HTTP/1.1 200"))
}

// MARK: #457 review, B1: waiting on a loop's future goes through the gate

// A future that completes while the gate is open gives its value.
@Test func theGateWaitGivesAFuturesValue() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let gate = LoopGate()
    let promise = group.next().makePromise(of: Int.self)
    group.next().scheduleTask(in: .milliseconds(20)) { promise.succeed(7) }
    #expect(try await gate.wait(promise.futureResult) == 7)
    #expect(gate.waitingOnLoops == 0)
    try await group.shutdownGracefully()
}

// The writer's case: it waits on a flush its loop never completes, and the
// server stops. Closing the gate resumes it (it doesn't hang, and nothing
// is left waiting); the future completing later resumes nothing twice.
@Test func closingTheGateResumesAWaiterWhoseFutureNeverCompletes() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let gate = LoopGate()
    let promise = group.next().makePromise(of: Void.self)
    let waiter = Task { () -> Bool in
        do { try await gate.wait(promise.futureResult); return false } catch { return error is LoopGate.Stopping }
    }
    while gate.waitingOnLoops == 0 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(gate.waiting == 0, "a stream's wait doesn't hold up a stop's drain")
    gate.close()
    #expect(await waiter.value, "the waiter got Stopping")
    #expect(gate.waitingOnLoops == 0)
    promise.succeed(())  // late: must not resume the continuation again
    try await Task.sleep(for: .milliseconds(50))
    try await group.shutdownGracefully()
}
