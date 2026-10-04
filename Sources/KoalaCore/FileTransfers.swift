import Foundation

public enum FileTransferDirection: String, Codable, Sendable {
    case toGuest = "to-guest"
    case fromGuest = "from-guest"
}

public enum FileTransferReplacement: String, Codable, Sendable {
    case failIfExists = "fail-if-exists"
    case replace
}

public enum FileTransferState: String, Codable, Sendable {
    case pending, streaming, committing, completed, cancelled, failed

    public var isTerminal: Bool { [.completed, .cancelled, .failed].contains(self) }
}

public struct FileTransferLimits: Codable, Equatable, Sendable {
    public let maxEntries: Int64
    public let maxTotalBytes: Int64
    public let maxEntryBytes: Int64

    public init(maxEntries: Int64, maxTotalBytes: Int64, maxEntryBytes: Int64) {
        self.maxEntries = maxEntries; self.maxTotalBytes = maxTotalBytes
        self.maxEntryBytes = maxEntryBytes
    }
}

public struct FileTransferCreation: Sendable {
    public let id: String
    public let operationID: String
    public let vmID: String
    public let runID: String
    public let direction: FileTransferDirection
    public let guestPath: String
    public let limits: FileTransferLimits
    public let replacement: FileTransferReplacement
    public let createdAt: String
    public let idempotencyKey: String?
    public let requestDigest: String?

    public init(
        id: String, operationID: String, vmID: String, runID: String,
        direction: FileTransferDirection, guestPath: String, limits: FileTransferLimits,
        replacement: FileTransferReplacement, createdAt: String,
        idempotencyKey: String? = nil, requestDigest: String? = nil
    ) {
        self.id = id; self.operationID = operationID; self.vmID = vmID; self.runID = runID
        self.direction = direction; self.guestPath = guestPath; self.limits = limits
        self.replacement = replacement; self.createdAt = createdAt
        self.idempotencyKey = idempotencyKey; self.requestDigest = requestDigest
    }
}

public struct FileTransferRecord: Codable, Equatable, Sendable {
    public let id: String
    public let operationID: String
    public let vmID: String
    public let runID: String
    public let direction: FileTransferDirection
    public let guestPath: String
    public let limits: FileTransferLimits
    public let replacement: FileTransferReplacement
    public let state: FileTransferState
    public let acknowledgedBytes: Int64
    public let acknowledgedEntries: Int64
    public let manifestDigest: String?
    public let errorCode: String?
    public let createdAt: String
    public let updatedAt: String
    public let finishedAt: String?
    public let retainUntil: String?
}

public struct FileTransferAcceptance: Sendable {
    public let transfer: FileTransferRecord
    public let replayed: Bool
}
