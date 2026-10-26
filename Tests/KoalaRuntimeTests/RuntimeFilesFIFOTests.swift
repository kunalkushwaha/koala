// L10C: RuntimeFiles refuses a FIFO in a private file's place at once (the
// worker can write its run directory, where reconnect.secret is read).
import Foundation
import Testing
@testable import KoalaRuntime

@Test func aFIFOInAPrivateFilesPlaceIsRefusedWithoutBlocking() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l10c-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fifo = root.appendingPathComponent("reconnect.secret")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    // A reader blocked in open() (the defect) is released after 3 s.
    Thread.detachNewThread {
        let deadline = Date().addingTimeInterval(5)
        Thread.sleep(forTimeInterval: 3)
        while Date() < deadline {
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if writer >= 0 { close(writer); return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    let started = Date()
    #expect(throws: (any Error).self) { _ = try RuntimeFiles.read(fifo, limit: 1024) }
    #expect(Date().timeIntervalSince(started) < 2, "the open blocked until a writer came")
    // A private regular file larger than the limit is refused, not read whole.
    let large = root.appendingPathComponent("large")
    try Data(count: 4096).write(to: large)
    chmod(large.path, 0o600)
    #expect(throws: (any Error).self) { _ = try RuntimeFiles.read(large, limit: 1024) }
    #expect(try RuntimeFiles.read(large, limit: 4096).count == 4096)
}
