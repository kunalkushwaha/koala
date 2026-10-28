import KoalaSystem
import Foundation
import KoalaManager
import KoalaWorker

public struct RuntimeStatusObservation: Codable, Equatable, Sendable {
    public let process: RuntimeProcessRecord
    public let response: WorkerControlResponse

    public init(process: RuntimeProcessRecord, response: WorkerControlResponse) {
        self.process = process
        self.response = response
    }
}

public struct ProductionRuntimeInspector: Sendable {
    private let runtimeRoot: URL
    private let control: UnixWorkerControlClient

    public init(runtimeRoot: URL) {
        self.runtimeRoot = runtimeRoot.standardizedFileURL
        self.control = UnixWorkerControlClient()
    }

    public func status(runID: String) async throws -> RuntimeStatusObservation {
        let handle = try handle(runID: runID)
        return RuntimeStatusObservation(
            process: RuntimeProcessRecord(
                runID: handle.runID, workerInstanceID: handle.workerInstanceID,
                pid: handle.pid, processStartIdentity: handle.processStartIdentity),
            response: try await control.status(handle))
    }

    public func stop(runID: String) async throws -> RuntimeStatusObservation {
        let handle = try handle(runID: runID)
        return RuntimeStatusObservation(
            process: RuntimeProcessRecord(
                runID: handle.runID, workerInstanceID: handle.workerInstanceID,
                pid: handle.pid, processStartIdentity: handle.processStartIdentity),
            response: try await control.stop(handle))
    }

    /// W17B: the guest's figures for a live run; unavailable on any failure.
    public func statistics(runID: String) async -> GuestStatistics {
        guard let handle = try? handle(runID: runID) else { return .unavailable("the VM's worker is not reachable") }
        return await control.statistics(handle)
    }

    public func leaseAvailable(runID: String) throws -> Bool {
        let layout = try RuntimeLayout(root: runtimeRoot, runID: runID)
        try RuntimeFiles.ensureExistingRun(layout)
        let descriptor = try RuntimeFiles.openPrivate(layout.lease, flags: O_RDWR)
        defer { close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK { return false }
        throw RuntimeProcessError.process("lease probe errno \(errno)")
    }

    private func handle(runID: String) throws -> ManagedWorkerHandle {
        let layout = try RuntimeLayout(root: runtimeRoot, runID: runID)
        try RuntimeFiles.ensureExistingRun(layout)
        let record = try RuntimeFiles.decode(
            RuntimeProcessRecord.self, from: layout.process, limit: 16 << 10)
        guard record.schemaVersion == 1, record.runID == runID else {
            throw RuntimeProcessError.invalidConfiguration("runtime process record")
        }
        let secret = try RuntimeFiles.read(layout.secret, limit: 128)
        guard secret.count == 32 else {
            throw RuntimeProcessError.invalidConfiguration("runtime secret")
        }
        return ManagedWorkerHandle(
            runID: record.runID, workerInstanceID: record.workerInstanceID,
            pid: record.pid, processStartIdentity: record.processStartIdentity,
            controlSocket: layout.socket, journal: layout.journal,
            reconnectSecret: secret, executionSocket: layout.executionSocket,
            streamSocket: layout.streamSocket)
    }
}
