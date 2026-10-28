import KoalaSystem
import Foundation
import KoalaAPI
import KoalaWorker

public struct UnixWorkerControlClient: WorkerControlCommunicating, Sendable {
    public init() {}

    public func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        try await request(operation: "status", handle: handle)
    }

    public func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        try await request(
            operation: "stop", handle: handle,
            receiveTimeoutSeconds: Self.stopReceiveTimeoutSeconds)
    }

    /// C09F1: the packet endpoint travels with the request (SCM_RIGHTS).
    public func reattachNetwork(_ handle: ManagedWorkerHandle, packet: Int32) async throws -> WorkerControlResponse {
        try await request(operation: "network-reattach", handle: handle, receiveTimeoutSeconds: 15, passing: packet)
    }

    /// W17B: the workload's figures as the guest reports them. A worker
    /// older than this operation closes the connection; that, like any other
    /// failure, is an unavailable answer here, never an error.
    public func statistics(_ handle: ManagedWorkerHandle) async -> GuestStatistics {
        let failed = GuestStatistics.unavailable(
            "the VM's worker did not answer (restart the VM if Koala was upgraded while it ran)")
        guard let authenticator = try? ReconnectAuthenticator(secret: handle.reconnectSecret, runID: handle.runID),
              let (data, nonce) = try? await exchange(
                operation: "statistics", handle: handle, authenticator: authenticator, receiveTimeoutSeconds: 4),
              let canonical = try? StrictJSON.canonicalObject(data, allowedTopLevelKeys: [
                "schemaVersion", "type", "runId", "workerInstanceId", "nonce", "protocol", "guest", "proof",
              ]),
              let response = try? JSONDecoder().decode(WorkerStatisticsResponse.self, from: canonical),
              response.workerInstanceId == handle.workerInstanceID,
              authenticator.verifyStatistics(response, nonce: nonce) else { return failed }
        return Self.checked(response.guest)
    }

    /// The worker's answer holds guest figures: an available answer must
    /// carry every figure within range; a reason is kept short.
    static func checked(_ guest: GuestStatistics) -> GuestStatistics {
        guard guest.available else {
            return .unavailable(String((guest.reason ?? "the guest gave no figures").prefix(120)))
        }
        guard let memory = guest.memoryBytes, let cpu = guest.cpuMicroseconds, let processes = guest.processes,
              memory >= 0, cpu >= 0, processes >= 0, guest.memoryLimitBytes.map({ $0 > 0 }) ?? true else {
            return .unavailable("the guest reported an impossible value")
        }
        return .reported(memoryBytes: UInt64(memory), memoryLimitBytes: guest.memoryLimitBytes.map(UInt64.init) ?? 0,
                         cpuMicroseconds: UInt64(cpu), processes: UInt64(processes))
    }

    /// A worker answers `stop` only once the guest is down: the full
    /// profile's poweroff request (up to 10 s), the graceful wait (15 s), then
    /// a forced stop, plus margin. A shorter wait reported a slow but healthy
    /// shutdown as `STOP_CONTROL_UNKNOWN` (W09B3).
    public static let stopReceiveTimeoutSeconds = 60

    private func request(
        operation: String, handle: ManagedWorkerHandle, receiveTimeoutSeconds: Int = 5,
        passing: Int32? = nil
    ) async throws -> WorkerControlResponse {
        let authenticator = try ReconnectAuthenticator(
            secret: handle.reconnectSecret, runID: handle.runID)
        let (responseData, nonce) = try await exchange(
            operation: operation, handle: handle, authenticator: authenticator,
            receiveTimeoutSeconds: receiveTimeoutSeconds, passing: passing)
        let canonical: Data
        do {
            canonical = try StrictJSON.canonicalObject(
                responseData, allowedTopLevelKeys: [
                    "schemaVersion", "type", "runId", "workerInstanceId", "nonce",
                    "proof", "protocol", "phase", "lastJournalSequence", "helperStatus",
                ])
        } catch { throw ManagerError.control("invalid response JSON") }
        let response: WorkerControlResponse
        do { response = try JSONDecoder().decode(WorkerControlResponse.self, from: canonical) }
        catch { throw ManagerError.control("invalid response shape") }
        guard response.workerInstanceId == handle.workerInstanceID,
              authenticator.verifyResponse(response, nonce: nonce) else {
            throw ManagerError.control("response authentication")
        }
        return response
    }

    /// One authenticated request and its raw answer, with the nonce used.
    private func exchange(
        operation: String, handle: ManagedWorkerHandle, authenticator: ReconnectAuthenticator,
        receiveTimeoutSeconds: Int, passing: Int32? = nil
    ) async throws -> (Data, String) {
        let nonce = ReconnectAuthenticator.makeNonce()
        let request = WorkerControlRequest(
            operation: operation, runId: handle.runID, nonce: nonce,
            proof: authenticator.proof(operation: operation, nonce: nonce))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(request)
        let socket = handle.controlSocket
        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let descriptor = try WorkerControlServer.connect(
                        to: socket, receiveTimeoutSeconds: receiveTimeoutSeconds)
                    defer { LibC.close(descriptor) }
                    continuation.resume(returning: try passing.map {
                        try WorkerControlServer.exchange(payload, on: descriptor, passing: $0)
                    } ?? WorkerControlServer.exchange(payload, on: descriptor))
                } catch { continuation.resume(throwing: error) }
            }
        }
        return (responseData, nonce)
    }
}
