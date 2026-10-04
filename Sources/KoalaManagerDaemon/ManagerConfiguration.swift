import Foundation

/// `koala-manager --config PATH` (C11). Strict JSON; every path absolute.
/// Installation (R02) writes this file; runtime trust keys come from the
/// signed release pipeline (R01).
struct DaemonConfiguration: Decodable {
    let schemaVersion: Int
    let stateRoot: String
    let storageRoot: String
    let runtimeRoot: String
    /// Every artifact record (image content, prepared images, runtime
    /// bundles, catalog entries) is relative to this one owner-only root.
    let artifactRoot: String
    let scratchRoot: String
    /// Default: `<DARWIN_USER_TEMP_DIR>/koala/manager.sock`.
    let socket: String?
    /// The signing identifier the worker (this executable) must carry.
    let workerCodeIdentifier: String
    let imageExtractor: String
    /// Key ID → base64 Ed25519 public key.
    let runtimeTrustKeys: [String: String]
    let defaultRuntimeDigests: [String: String]
    let catalogDigests: [String: String]
    let runtimeDigestsByFamily: [String: String]
    let maximumActiveConnections: Int?
    /// Pins registry TLS to one leaf certificate (private/test registries).
    let registryLeafSHA256: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, stateRoot, storageRoot, runtimeRoot, artifactRoot
        case scratchRoot, socket, workerCodeIdentifier, imageExtractor, runtimeTrustKeys
        case defaultRuntimeDigests, catalogDigests, runtimeDigestsByFamily
        case maximumActiveConnections, registryLeafSHA256
    }

    static func load(_ path: String) throws -> DaemonConfiguration {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DaemonError.configuration("not a JSON object")
        }
        let known = Set(CodingKeys.allCases.map(\.rawValue))
        if let unknown = Set(object.keys).subtracting(known).sorted().first {
            throw DaemonError.configuration("unknown field \(unknown)")
        }
        let value = try JSONDecoder().decode(DaemonConfiguration.self, from: data)
        guard value.schemaVersion == 1 else { throw DaemonError.configuration("schemaVersion") }
        for path in [value.stateRoot, value.storageRoot, value.runtimeRoot, value.artifactRoot,
                     value.scratchRoot, value.imageExtractor] + [value.socket].compactMap({ $0 })
        where !path.hasPrefix("/") {
            throw DaemonError.configuration("path is not absolute: \(path)")
        }
        guard !value.workerCodeIdentifier.isEmpty, !value.runtimeTrustKeys.isEmpty,
              (value.maximumActiveConnections ?? 32) > 0 else {
            throw DaemonError.configuration("worker identity, trust keys and connection budget")
        }
        return value
    }
}

enum DaemonError: Error, CustomStringConvertible {
    case configuration(String)
    case usage
    var description: String {
        switch self {
        case .configuration(let value): "invalid configuration: \(value)"
        case .usage: "usage: koala-manager --config PATH | koala-manager worker --run-dir PATH"
        }
    }
}
