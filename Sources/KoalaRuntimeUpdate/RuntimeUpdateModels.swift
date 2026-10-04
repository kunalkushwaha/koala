import CryptoKit
import Foundation
import KoalaCore
import KoalaRuntimeBundle

public struct RuntimeUpdateInput: Equatable, Sendable {
    public let bundleDigest: String
    public let rollback: Bool

    public init(bundleDigest: String, rollback: Bool = false) {
        self.bundleDigest = bundleDigest
        self.rollback = rollback
    }
}

public struct RuntimeUpdateRecoveryResult: Codable, Equatable, Sendable {
    public let operationId: String
    public let state: String
    public let errorCode: String?

    public init(operationId: String, state: String, errorCode: String?) {
        self.operationId = operationId
        self.state = state
        self.errorCode = errorCode
    }
}

public struct RuntimeHostCapabilityCatalog: Sendable {
    private let values: [String: RuntimeHostCapabilities]

    public init(values: [String: RuntimeHostCapabilities]) {
        self.values = values
    }

    public func capabilities(profileID: String) -> RuntimeHostCapabilities? {
        values[profileID]
    }
}

public enum RuntimeUpdateETag {
    /// The VM generation tag (unchanged encoding, now shared from KoalaCore).
    public static func value(vmID: String, generation: Int64) -> String {
        VMGenerationETag.value(vmID: vmID, generation: generation)
    }
}

public enum RuntimeUpdateError: Error, Equatable, Sendable {
    case invalidRequest
    case invalidProfile
}
