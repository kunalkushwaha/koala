import CryptoKit
import Foundation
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
    public static func value(vmID: String, generation: Int64) -> String {
        var input = Data("koala.runtime-generation.v1".utf8)
        input.append(0)
        input.append(contentsOf: vmID.utf8)
        input.append(0)
        input.append(contentsOf: String(generation).utf8)
        let encoded = Data(SHA256.hash(data: input)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\"k1.\(encoded)\""
    }
}

public enum RuntimeUpdateError: Error, Equatable, Sendable {
    case invalidRequest
    case invalidProfile
}
