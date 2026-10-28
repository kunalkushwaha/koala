import Crypto
import Foundation

public final class ReconnectAuthenticator: @unchecked Sendable {
    private let secret: SymmetricKey
    private let runID: String
    private let lock = NSLock()
    /// Nonces seen within the replay window, with their issue time (ms).
    private var used: [String: Int64] = [:]
    private let now: @Sendable () -> Date

    /// A request nonce is accepted only within this distance of its issue
    /// time; older nonces are forgotten, so the replay set stays bounded by
    /// the request rate instead of filling up over a long-lived run.
    public static let replayWindowMilliseconds: Int64 = 120_000
    static let maximumNoncesInWindow = 16_384

    /// A fresh request nonce: 16 hex digits of issue time in Unix
    /// milliseconds, then 48 random hex digits. The proof covers it whole.
    public static func makeNonce(at date: Date = Date()) -> String {
        let millis = UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded(.down)))
        var random = SystemRandomNumberGenerator()
        let tail = (0..<3).map { _ in String(format: "%016llx", random.next() as UInt64) }.joined()
        return String(format: "%016llx", millis) + tail
    }

    public init(secret: Data, runID: String, now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard (32...128).contains(secret.count) else {
            throw WorkerError.invalidBootstrap("authentication secret length")
        }
        self.secret = SymmetricKey(data: secret); self.runID = runID; self.now = now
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

    /// W17B: a statistics answer's proof covers the nonce, the worker
    /// instance and the exact `guest` bytes.
    public func statisticsProof(nonce: String, workerInstanceID: String, guest: GuestStatistics) -> String {
        Self.hex(HMAC<SHA256>.authenticationCode(
            for: Self.statisticsMessage(runID: runID, nonce: nonce, workerInstanceID: workerInstanceID, guest: guest),
            using: secret))
    }

    public func verifyStatistics(_ response: WorkerStatisticsResponse, nonce: String) -> Bool {
        guard response.schemaVersion == 1, response.type == "statistics-response",
              response.runId == runID, response.nonce == nonce, response.protocolVersion.major == 1,
              let proof = Self.decodeHex(response.proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: Self.statisticsMessage(
                runID: runID, nonce: nonce, workerInstanceID: response.workerInstanceId, guest: response.guest),
            using: secret)
    }

    static func statisticsMessage(runID: String, nonce: String, workerInstanceID: String, guest: GuestStatistics) -> Data {
        Data("1\nstatistics\n\(runID)\n\(nonce)\n\(workerInstanceID)\n".utf8) + guest.canonical
    }

    public func authenticate(_ request: WorkerControlRequest) throws {
        let message = Data("1\n\(request.operation)\n\(runID)\n\(request.nonce)".utf8)
        guard let proofBytes = Self.decodeHex(request.proof) else {
            throw WorkerError.authenticationFailed
        }
        guard request.schemaVersion == 1, request.type == "control-request",
              request.runId == runID, ["status", "stop", "network-reattach", "statistics"].contains(request.operation),
              (32...128).contains(request.nonce.utf8.count),
              request.nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              HMAC<SHA256>.isValidAuthenticationCode(
                  proofBytes, authenticating: message, using: secret) else {
            throw WorkerError.authenticationFailed
        }
        try reserveNonce(request.nonce)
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
              [
                "execution-start", "execution-query", "execution-cancel", "execution-abandon",
              ].contains(request.operation),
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
        try reserveNonce(request.nonce)
    }

    public func streamAttachProof(
        executionID: String, afterSequence: UInt64?, wantsWrite: Bool, nonce: String
    ) -> String {
        let value = Self.streamAttachValue(
            runID: runID, executionID: executionID, afterSequence: afterSequence,
            wantsWrite: wantsWrite, nonce: nonce)
        return Self.hex(HMAC<SHA256>.authenticationCode(
            for: Data(value.utf8), using: secret))
    }

    public func authenticateStreamAttach(_ request: WorkerStreamAttachRequest) throws {
        let value = Self.streamAttachValue(
            runID: runID, executionID: request.executionId,
            afterSequence: request.afterSequence, wantsWrite: request.wantsWrite,
            nonce: request.nonce)
        guard let proofBytes = Self.decodeHex(request.proof),
              request.schemaVersion == 1, request.type == "stream-attach",
              request.runId == runID,
              UUID(uuidString: request.executionId)?.uuidString.lowercased()
                == request.executionId,
              (32...128).contains(request.nonce.utf8.count),
              request.nonce.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              HMAC<SHA256>.isValidAuthenticationCode(
                proofBytes, authenticating: Data(value.utf8), using: secret) else {
            throw WorkerError.authenticationFailed
        }
        try reserveNonce(request.nonce)
    }

    public func streamAttachResponseProof(
        nonce: String, workerInstanceID: String, attachment: ExecutionStreamAttachment
    ) -> String {
        let value = Self.streamAttachResponseValue(
            runID: runID, nonce: nonce, workerInstanceID: workerInstanceID,
            attachment: attachment)
        return Self.hex(HMAC<SHA256>.authenticationCode(
            for: Data(value.utf8), using: secret))
    }

    public func verifyStreamAttachResponse(
        _ response: WorkerStreamAttachResponse, nonce: String
    ) -> Bool {
        guard response.schemaVersion == 1, response.type == "stream-attached",
              response.runId == runID, response.nonce == nonce,
              response.protocolVersion == WorkerProtocolVersion(major: 1, minor: 2),
              let proof = Self.decodeHex(response.proof) else { return false }
        let attachment = ExecutionStreamAttachment(
            subscriberID: response.subscriberId,
            executionID: response.executionId,
            mode: response.mode, writer: response.writer)
        let value = Self.streamAttachResponseValue(
            runID: runID, nonce: nonce,
            workerInstanceID: response.workerInstanceId, attachment: attachment)
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: Data(value.utf8), using: secret)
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
              response.protocolVersion == WorkerProtocolVersion(major: 1, minor: 2),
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
            "\(status.observedAt ?? "null")\n\(status.lastJournalSequence)" +
            (status.startErrno.map { "\nstart-errno \($0)" } ?? "")
    }

    private static func streamAttachValue(
        runID: String, executionID: String, afterSequence: UInt64?,
        wantsWrite: Bool, nonce: String
    ) -> String {
        let cursor = afterSequence.map(String.init) ?? "null"
        return "stream-v1\nattach\n\(runID)\n\(executionID)\n" +
            "\(cursor)\n\(wantsWrite ? 1 : 0)\n\(nonce)"
    }

    private static func streamAttachResponseValue(
        runID: String, nonce: String, workerInstanceID: String,
        attachment: ExecutionStreamAttachment
    ) -> String {
        "stream-v1\nresponse\n\(runID)\n\(nonce)\n\(workerInstanceID)\n" +
            "\(attachment.subscriberID)\n\(attachment.executionID)\n" +
            "\(attachment.mode.rawValue)\n\(attachment.writer ? 1 : 0)"
    }

    // MARK: Transfer attach

    public func transferAttachProof(_ request: WorkerTransferAttachRequest) -> String {
        Self.hex(HMAC<SHA256>.authenticationCode(
            for: Data(Self.transferAttachValue(runID: runID, request).utf8), using: secret))
    }

    public func authenticateTransferAttach(_ request: WorkerTransferAttachRequest) throws {
        guard let proofBytes = Self.decodeHex(request.proof),
              request.schemaVersion == 1, request.type == "transfer-attach",
              request.runId == runID,
              (32...128).contains(request.nonce.utf8.count),
              request.nonce.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              HMAC<SHA256>.isValidAuthenticationCode(
                proofBytes, authenticating: Data(Self.transferAttachValue(
                    runID: runID, request).utf8), using: secret) else {
            throw WorkerError.authenticationFailed
        }
        try reserveNonce(request.nonce)
    }

    public func transferAttachResponseProof(
        nonce: String, workerInstanceID: String, transferID: String
    ) -> String {
        let value = "transfer-v1\nresponse\n\(runID)\n\(nonce)\n\(workerInstanceID)\n\(transferID)"
        return Self.hex(HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: secret))
    }

    public func verifyTransferAttachResponse(
        _ response: WorkerTransferAttachResponse, nonce: String
    ) -> Bool {
        guard response.schemaVersion == 1, response.type == "transfer-attached",
              response.runId == runID, response.nonce == nonce,
              let proof = Self.decodeHex(response.proof) else { return false }
        let value = "transfer-v1\nresponse\n\(runID)\n\(nonce)\n" +
            "\(response.workerInstanceId)\n\(response.transferId)"
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: Data(value.utf8), using: secret)
    }

    private static func transferAttachValue(
        runID: String, _ request: WorkerTransferAttachRequest
    ) -> String {
        "transfer-v1\nattach\n\(runID)\n\(request.transferId)\n\(request.direction)\n" +
            "\(request.guestPath)\n\(request.replacement)\n\(request.maxEntries)\n" +
            "\(request.maxTotalBytes)\n\(request.maxEntryBytes)\n\(request.nonce)"
    }

    /// Replay protection: the nonce's issue time must be within the window
    /// of now, and the nonce unseen within the window. Expired entries are
    /// dropped first, so a long-lived run never exhausts the set (W08C).
    private func reserveNonce(_ nonce: String) throws {
        guard nonce.utf8.count >= 32, let issued = Int64(nonce.prefix(16), radix: 16) else {
            throw WorkerError.authenticationFailed
        }
        let current = Int64((now().timeIntervalSince1970 * 1000).rounded(.down))
        let window = Self.replayWindowMilliseconds
        guard abs(current - issued) <= window else { throw WorkerError.authenticationFailed }
        try lock.withLock {
            used = used.filter { current - $0.value <= window }
            guard used[nonce] == nil else { throw WorkerError.replayedNonce }
            guard used.count < Self.maximumNoncesInWindow else { throw WorkerError.authenticationFailed }
            used[nonce] = issued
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

    private static func hex<C: Sequence>(_ bytes: C) -> String where C.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
