// L10E: the guest writes the console file Cloud Hypervisor appends to, so the
// relay releases what it has copied (the file's blocks, not its size) and
// skips a backlog beyond its limit: the host's disk use stays bounded.
#if os(Linux)
import Foundation
import Testing
@testable import KoalaWorker

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l10e-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Appends `chunks` of 64 KiB to `url`, as Cloud Hypervisor appends console output.
private func append(_ url: URL, chunks: Int, pause: UInt32 = 0) {
    let fd = open(url.path, O_WRONLY | O_APPEND | O_CLOEXEC)
    defer { close(fd) }
    let chunk = [UInt8](repeating: 0x41, count: 64 * 1024)
    for _ in 0..<chunks {
        _ = chunk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if pause > 0 { usleep(pause) }
    }
}

private func sizes(_ url: URL) -> (apparent: Int64, allocated: Int64) {
    var info = stat()
    stat(url.path, &info)
    return (Int64(info.st_size), Int64(info.st_blocks) * 512)
}

@Test func theRelayReleasesWhatItCopied() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let console = root.appendingPathComponent("console.log"), copy = root.appendingPathComponent("serial")
    FileManager.default.createFile(atPath: console.path, contents: nil)
    FileManager.default.createFile(atPath: copy.path, contents: nil)
    let output = try FileHandle(forWritingTo: copy)
    let relay = ConsoleRelay()
    relay.start(file: console, output: output)
    append(console, chunks: 128, pause: 2_000)  // 8 MiB, while the relay runs
    usleep(300_000)
    relay.stop()
    usleep(300_000)
    try output.close()
    #expect(sizes(copy).apparent == 8 << 20, "every byte copied while the relay kept up")
    let file = sizes(console)
    #expect(file.apparent == 8 << 20 && file.allocated < 1 << 20, "\(file)")
}

@Test func aBacklogBeyondTheLimitIsSkipped() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let console = root.appendingPathComponent("console.log"), copy = root.appendingPathComponent("serial")
    FileManager.default.createFile(atPath: console.path, contents: nil)
    FileManager.default.createFile(atPath: copy.path, contents: nil)
    append(console, chunks: 48)  // 3 MiB before the relay starts
    let output = try FileHandle(forWritingTo: copy)
    let relay = ConsoleRelay(backlogLimit: 1 << 20)
    relay.start(file: console, output: output)
    usleep(300_000)
    relay.stop()
    usleep(300_000)
    try output.close()
    #expect(sizes(copy).apparent < 3 << 20)
    #expect(sizes(console).allocated < 1 << 20, "\(sizes(console))")
}
#endif
