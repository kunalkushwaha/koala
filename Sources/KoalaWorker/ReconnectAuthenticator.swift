import CryptoKit
import Foundation

public final class ReconnectAuthenticator: @unchecked Sendable {
    private let secret: SymmetricKey
    private let runID: String
    private let lock = NSLock()
    private var used: Set<String> = []

    public init(secret: Data, runID: String) throws {
        guard (32...128).contains(secret.count) else {
            throw WorkerError.invalidBootstrap("authentication secret length")
        }
        self.secret = SymmetricKey(data: secret); self.runID = runID
    }

    public func proof(operation: String, nonce: String) -> String {
        let message = Data("1\n\(operation)\n\(runID)\n\(nonce)".utf8)
        return Self.hex(HMAC<SHA256>.authenticationCode(for: message, using: secret))
    }

    public func responseProof(
        nonce: String, workerInstanceID: String, phase: WorkerControlPhase,
        lastJournalSequence: UInt64, helperStatus: WorkerHelperStatus
    ) -> String {
        let value = "1\nresponse\n\(runID)\n\(nonce)\n\(workerInstanceID)\n" +
            "\(phase.rawValue)\n\(lastJournalSequence)\n\(helperStatus.rawValue)"
        let message = Data(value.utf8)
        return Self.hex(HMAC<SHA256>.authenticationCode(for: message, using: secret))
    }

    public func verifyResponse(_ response: WorkerControlResponse, nonce: String) -> Bool {
        guard response.schemaVersion == 1, response.type == "control-response",
              response.runId == runID, response.nonce == nonce,
              response.protocolVersion.major == 1,
              let proof = Self.decodeHex(response.proof) else { return false }
        let value = "1\nresponse\n\(runID)\n\(nonce)\n\(response.workerInstanceId)\n" +
            "\(response.phase.rawValue)\n\(response.lastJournalSequence)\n" +
            "\(response.helperStatus.rawValue)"
        let message = Data(value.utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: message, using: secret)
    }

    public func authenticate(_ request: WorkerControlRequest) throws {
        let message = Data("1\n\(request.operation)\n\(runID)\n\(request.nonce)".utf8)
        guard let proofBytes = Self.decodeHex(request.proof) else {
            throw WorkerError.authenticationFailed
        }
        guard request.schemaVersion == 1, request.type == "control-request",
              request.runId == runID, ["status", "stop"].contains(request.operation),
              (32...128).contains(request.nonce.utf8.count),
              request.nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              HMAC<SHA256>.isValidAuthenticationCode(
                  proofBytes, authenticating: message, using: secret) else {
            throw WorkerError.authenticationFailed
        }
        try lock.withLock {
            guard !used.contains(request.nonce) else { throw WorkerError.replayedNonce }
            guard used.count < 4096 else { throw WorkerError.authenticationFailed }
            used.insert(request.nonce)
        }
    }

    public func executionProof(
        operation: String, executionID: String, kind: WorkerExecutionKind,
        requestDigest: String, nonce: String
    ) -> String {
        let value = "execution-v1\n\(operation)\n\(runID)\n\(executionID)\n" +
            "\(kind.rawValue)\n\(requestDigest)\n\(nonce)"
        return Self.hex(HMAC<SHA256>.authenticationCode(
            for: Data(value.utf8), using: secret))
    }

    public func authenticateExecution(_ request: WorkerExecutionRequest) throws {
        let value = "execution-v1\n\(request.operation)\n\(runID)\n" +
            "\(request.executionId)\n\(request.kind.rawValue)\n" +
            "\(request.requestDigest)\n\(request.nonce)"
        guard let proofBytes = Self.decodeHex(request.proof),
              request.schemaVersion == 1, request.type == "execution-request",
              request.runId == runID,
              ["execution-start", "execution-query"].contains(request.operation),
              (request.operation == "execution-start") == (request.spec != nil),
              UUID(uuidString: request.executionId)?.uuidString.lowercased()
                == request.executionId,
              request.requestDigest.utf8.count == 64,
              request.requestDigest.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              (32...128).contains(request.nonce.utf8.count),
              request.nonce.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              HMAC<SHA256>.isValidAuthenticationCode(
                proofBytes, authenticating: Data(value.utf8), using: secret) else {
            throw WorkerError.authenticationFailed
        }
        try lock.withLock {
            guard !used.contains(request.nonce) else { throw WorkerError.replayedNonce }
            guard used.count < 4096 else { throw WorkerError.authenticationFailed }
            used.insert(request.nonce)
        }
    }

    public func executionResponseProof(
        nonce: String, workerInstanceID: String, status: WorkerExecutionStatus
    ) -> String {
        let value = Self.executionResponseValue(
            runID: runID, nonce: nonce, workerInstanceID: workerInstanceID,
            status: status)
        return Self.hex(HMAC<SHA256>.authenticationCode(
            for: Data(value.utf8), using: secret))
    }

    public func verifyExecutionResponse(
        _ response: WorkerExecutionResponse, nonce: String
    ) -> Bool {
        guard response.schemaVersion == 1, response.type == "execution-response",
              response.runId == runID, response.nonce == nonce,
              response.protocolVersion == WorkerProtocolVersion(major: 1, minor: 1),
              let proof = Self.decodeHex(response.proof) else { return false }
        let value = Self.executionResponseValue(
            runID: runID, nonce: nonce,
            workerInstanceID: response.workerInstanceId, status: response.status)
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: Data(value.utf8), using: secret)
    }

    private static func executionResponseValue(
        runID: String, nonce: String, workerInstanceID: String,
        status: WorkerExecutionStatus
    ) -> String {
        "execution-v1\nresponse\n\(runID)\n\(nonce)\n\(workerInstanceID)\n" +
            "\(status.executionId)\n\(status.requestDigest)\n\(status.kind.rawValue)\n" +
            "\(status.state.rawValue)\n\(status.reason?.rawValue ?? "null")\n" +
            "\(status.exitCode.map(String.init) ?? "null")\n" +
            "\(status.signal.map(String.init) ?? "null")\n" +
            "\(status.observedAt ?? "null")\n\(status.lastJournalSequence)"
    }

    private static func decodeHex(_ value: String) -> Data? {
        guard value.utf8.count == 64 else { return nil }
        var bytes = [UInt8](); bytes.reserveCapacity(32)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            bytes.append(byte); index = next
        }
        return Data(bytes)
    }

    private static func hex<C: Sequence>(_ bytes: C) -> String where C.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
