import Dispatch
import Foundation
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
