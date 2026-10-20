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
}
