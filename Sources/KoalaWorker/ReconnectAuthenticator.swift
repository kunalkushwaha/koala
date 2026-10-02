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
        return HMAC<SHA256>.authenticationCode(for: message, using: secret)
            .map { String(format: "%02x", $0) }.joined()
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
}
