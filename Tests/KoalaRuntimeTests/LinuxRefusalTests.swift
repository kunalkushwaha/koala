import Foundation
import KoalaSystem
@testable import KoalaRuntime
import KoalaWorker
import Testing

// L01C2: the refusal that keeps a worker from starting unconfined on Linux:
// the plain spawn refuses (L07C confines the worker with spawnConfinedWorker;
// its own check is in LinuxWorkerConfinementTests). The Linux process checks
// (L06B) are in LinuxProcessCheckTests.

private func scratchDirectory(_ label: String) throws -> URL {
    let value = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-l01c2-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: value, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return value
}

#if !canImport(Darwin)
// MARK: L01C2: nothing starts a worker unconfined

/// The spawn step refuses without starting a process; `launch` reports that
/// as "definitely not started" and removes the run's files (the existing
/// failed-spawn path).
@Test func linuxSpawnRefusesWithoutStartingAProcess() throws {
    let directory = try scratchDirectory("linux-spawn")
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent("ran")
    #expect(throws: RuntimeProcessError.process(workerConfinementUnavailable)) {
        _ = try ProductionWorkerRuntime.spawn(
            executable: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [marker.path],
            descriptors: [], temporaryDirectory: directory)
    }
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

#endif
