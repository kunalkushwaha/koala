import KoalaSystem
import Foundation
import KoalaAPI
import KoalaWorker

public struct UnixWorkerExecutionClient: WorkerExecutionCommunicating, Sendable {
    public init() {}

    public func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        try await request(
            operation: "execution-start", handle: handle, executionID: executionID,
            kind: kind, requestDigest: try spec.digest(), spec: spec)
    }

    public func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        try await request(
            operation: "execution-query", handle: handle, executionID: executionID,
            kind: kind, requestDigest: requestDigest, spec: nil)
    }

    public func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        // The worker sends TERM, waits its grace, sends KILL and then waits
        // for the exit, so a working cancel outlasts the default timeout.
        try await request(
            operation: "execution-cancel", handle: handle,
            executionID: executionID, kind: kind,
            requestDigest: requestDigest, spec: nil,
            receiveTimeoutSeconds: Self.cancelReceiveTimeoutSeconds)
    }

    public func abandon(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        try await request(
            operation: "execution-abandon", handle: handle, executionID: executionID,
            kind: kind, requestDigest: requestDigest, spec: nil)
    }

    /// Grace (2 s) + kill observation (up to 5 s) + guest RPC margin.
    public static let cancelReceiveTimeoutSeconds = 20

    private func request(
        operation: String, handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String, spec: WorkerExecutionSpec?,
        receiveTimeoutSeconds: Int = 5
    ) async throws -> WorkerExecutionStatus {
        let authenticator = try ReconnectAuthenticator(
            secret: handle.reconnectSecret, runID: handle.runID)
        let nonce = ReconnectAuthenticator.makeNonce()
        let proof = authenticator.executionProof(
            operation: operation, executionID: executionID,
            kind: kind, requestDigest: requestDigest, nonce: nonce)
        let request = WorkerExecutionRequest(
            operation: operation, runId: handle.runID, executionId: executionID,
            kind: kind, requestDigest: requestDigest, nonce: nonce,
            proof: proof, spec: spec)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(request)
        let socket = handle.executionSocket
        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let descriptor = try WorkerControlServer.connect(
                        to: socket, receiveTimeoutSeconds: receiveTimeoutSeconds)
                    defer { LibC.close(descriptor) }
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
                    "proof", "protocol", "status",
                ])
        } catch { throw ManagerError.control("invalid execution response JSON") }
        let response: WorkerExecutionResponse
        do { response = try JSONDecoder().decode(WorkerExecutionResponse.self, from: canonical) }
        catch { throw ManagerError.control("invalid execution response shape") }
        guard try encoder.encode(response) == canonical,
              response.workerInstanceId == handle.workerInstanceID,
              response.status.executionId == executionID,
              response.status.requestDigest == requestDigest,
              response.status.kind == kind,
              authenticator.verifyExecutionResponse(response, nonce: nonce) else {
            throw ManagerError.control("execution response authentication")
        }
        return response.status
    }
}
