import KoalaSystem
import Foundation
import KoalaAPI

public actor WorkerExecutionEndpoint {
    private let runID: String
    private let workerInstanceID: String
    private let engine: WorkerExecutionEngine
    private let authenticator: ReconnectAuthenticator

    public init(
        runID: String, workerInstanceID: String, engine: WorkerExecutionEngine,
        authenticator: ReconnectAuthenticator
    ) {
        self.runID = runID; self.workerInstanceID = workerInstanceID
        self.engine = engine; self.authenticator = authenticator
    }

    public func handle(_ data: Data) async throws -> Data {
        guard data.count <= 1 << 20 else { throw WorkerError.authenticationFailed }
        let canonical: Data
        do {
            canonical = try StrictJSON.canonicalObject(
                data, allowedTopLevelKeys: [
                    "schemaVersion", "type", "operation", "runId", "executionId",
                    "kind", "requestDigest", "nonce", "proof", "spec",
                ])
        } catch { throw WorkerError.authenticationFailed }
        let request: WorkerExecutionRequest
        do { request = try JSONDecoder().decode(WorkerExecutionRequest.self, from: canonical) }
        catch { throw WorkerError.authenticationFailed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard try encoder.encode(request) == canonical else {
            throw WorkerError.authenticationFailed
        }
        try authenticator.authenticateExecution(request)
        let status: WorkerExecutionStatus
        switch request.operation {
        case "execution-start":
            guard let spec = request.spec else { throw WorkerError.authenticationFailed }
            status = try await engine.start(
                executionID: request.executionId, kind: request.kind,
                requestDigest: request.requestDigest, spec: spec)
        case "execution-query":
            status = try await engine.query(
                executionID: request.executionId,
                requestDigest: request.requestDigest)
        case "execution-cancel":
            status = try await engine.cancel(
                executionID: request.executionId, kind: request.kind,
                requestDigest: request.requestDigest)
        case "execution-abandon":
            status = try await engine.abandon(
                executionID: request.executionId, kind: request.kind,
                requestDigest: request.requestDigest)
        default: throw WorkerError.authenticationFailed
        }
        let proof = authenticator.executionResponseProof(
            nonce: request.nonce, workerInstanceID: workerInstanceID, status: status)
        return try encoder.encode(WorkerExecutionResponse(
            runId: runID, workerInstanceId: workerInstanceID,
            nonce: request.nonce, proof: proof, status: status))
    }
}

public final class WorkerExecutionServer: @unchecked Sendable {
    private let listener: Int32
    private let expectedUID: uid_t
    private let endpoint: WorkerExecutionEndpoint

    public init(
        inheritedListener: Int32, expectedUID: uid_t = geteuid(),
        endpoint: WorkerExecutionEndpoint
    ) throws {
        guard inheritedListener >= 3 else {
            throw WorkerError.invalidBootstrap("execution listener")
        }
        var socketType: Int32 = 0
        var length = socklen_t(MemoryLayout.size(ofValue: socketType))
        guard getsockopt(inheritedListener, SOL_SOCKET, SO_TYPE, &socketType, &length) == 0,
              socketType == LibC.streamSocket else {
            throw WorkerError.invalidBootstrap("execution listener is not a stream socket")
        }
        self.listener = inheritedListener; self.expectedUID = expectedUID
        self.endpoint = endpoint
    }

    public func serveOne() async throws {
        let connection = try await WorkerControlServer.acceptOwner(
            listener: listener, expectedUID: expectedUID)
        defer { close(connection) }
        let body = try WorkerControlServer.readFrame(connection)
        let response = try await endpoint.handle(body)
        try WorkerControlServer.writeFrame(response, to: connection)
    }
}
