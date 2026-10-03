import Darwin
import Foundation
import KoalaAPI
import KoalaWorker

public struct UnixWorkerControlClient: WorkerControlCommunicating, Sendable {
    public init() {}

    public func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        try await request(operation: "status", handle: handle)
    }

    public func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse {
        try await request(operation: "stop", handle: handle)
    }

    private func request(
        operation: String, handle: ManagedWorkerHandle
    ) async throws -> WorkerControlResponse {
        let authenticator = try ReconnectAuthenticator(
            secret: handle.reconnectSecret, runID: handle.runID)
        let nonce = (UUID().uuidString + UUID().uuidString)
            .lowercased().replacingOccurrences(of: "-", with: "")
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
                    let descriptor = try WorkerControlServer.connect(to: socket)
                    defer { Darwin.close(descriptor) }
                    continuation.resume(
                        returning: try WorkerControlServer.exchange(payload, on: descriptor))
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
