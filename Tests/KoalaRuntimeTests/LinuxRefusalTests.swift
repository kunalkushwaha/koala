import Foundation
import KoalaSystem
@testable import KoalaRuntime
import KoalaWorker
import Testing

// L01C2: the refusal layers that keep workers from running on Linux until
// worker confinement exists (L04) and Linux process checks exist (L06).

private func scratchDirectory(_ label: String) throws -> URL {
    let value = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-l01c2-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: value, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return value
}

#if !canImport(Darwin)
// MARK: L01C2: no worker confinement on Linux yet, so no worker runs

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

/// A worker started some other way stops before reading its bootstrap.
@Test func linuxWorkerSandboxCheckRefuses() throws {
    let directory = try scratchDirectory("linux-sandbox")
    defer { try? FileManager.default.removeItem(at: directory) }
    let bootstrap = WorkerBootstrap(
        vmId: "vm-1", runId: "run-1", workerInstanceId: "worker-1",
        specGeneration: 1, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        descriptors: ["bootstrap-manifest": 3])
    let layout = try RuntimeLayout(root: directory, runID: "run-1")
    #expect(throws: RuntimeProcessError.invalidConfiguration("worker is not sandboxed: \(workerConfinementUnavailable)")) {
        try ProductionWorkerProcess.verifySandbox(bootstrap: bootstrap, layout: layout)
    }
}

/// Linux's default executable verifier and process-identity reader refuse
/// (their Linux forms are L06).
@Test func linuxDefaultProcessChecksRefuse() {
    #expect(throws: RuntimeProcessError.codeIdentity("executable verification is not available on this host yet")) {
        try defaultWorkerExecutableVerifier().verify(executable: URL(fileURLWithPath: "/bin/true"), identifier: "x")
    }
    #expect(throws: RuntimeProcessError.process("process identity is not available on this host yet")) {
        _ = try defaultWorkerProcessIdentityReader().identity(pid: getpid())
    }
}
#endif
