import Foundation
import KoalaCore
import KoalaLogs
import KoalaSecrets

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
    /// Log spool bounds and retention (W08A3); defaults when absent.
    let logs: LogSettings?
    /// Audit retention (W08D1); absent: the default, or the log retention if longer.
    let audit: AuditSettings?
    /// The signed `koala-net` (S01B2A). Absent: VMs boot without a NIC, and a
    /// spec with grants or publication is refused with NETWORK_UNAVAILABLE.
    let networkHelper: String?
    /// The signed `KoalaBroker.app/Contents/MacOS/koala-broker` (B01A2b).
    /// Absent: a spec with broker grants is refused with NETWORK_UNAVAILABLE.
    let brokerHelper: String?
    /// L08F3 (Linux): each helper's `sha256:` identity, which the installer
    /// takes from the verified payload; when present, the helper is checked
    /// against it at each spawn, as the worker is (`workerCodeIdentifier`).
    let imageExtractorIdentifier: String?
    let networkHelperIdentifier: String?
    let brokerHelperIdentifier: String?
    /// L06D1: the Linux secret store. Absent on Linux: secrets and registry
    /// logins refuse. Refused on macOS (the Keychain).
    let secrets: SecretStoreSettings?
    /// L06D3a: the broker's own credential files (Linux). Absent: broker
    /// credential calls refuse. Refused on macOS.
    let brokerCredentials: BrokerCredentialSettings?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, stateRoot, storageRoot, runtimeRoot, artifactRoot
        case scratchRoot, socket, workerCodeIdentifier, imageExtractor, runtimeTrustKeys
        case defaultRuntimeDigests, catalogDigests, runtimeDigestsByFamily
        case maximumActiveConnections, registryLeafSHA256, logs, audit, networkHelper, brokerHelper, secrets
        case brokerCredentials
        case imageExtractorIdentifier, networkHelperIdentifier, brokerHelperIdentifier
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
        if let logs = object["logs"] {
            guard let logs = logs as? [String: Any] else { throw DaemonError.configuration("logs") }
            let allowed = Set(LogSettings.CodingKeys.allCases.map(\.rawValue))
            if let unknown = Set(logs.keys).subtracting(allowed).sorted().first {
                throw DaemonError.configuration("unknown field logs.\(unknown)")
            }
        }
        for (field, allowed) in [("audit", Set(AuditSettings.CodingKeys.allCases.map(\.rawValue))),
                                 ("secrets", Set(SecretStoreSettings.CodingKeys.allCases.map(\.rawValue))),
                                 ("brokerCredentials", Set(BrokerCredentialSettings.CodingKeys.allCases.map(\.rawValue)))] {
            guard let nested = object[field] else { continue }
            guard let nested = nested as? [String: Any] else { throw DaemonError.configuration(field) }
            if let unknown = Set(nested.keys).subtracting(allowed).sorted().first {
                throw DaemonError.configuration("unknown field \(field).\(unknown)")
            }
        }
        let value: DaemonConfiguration
        do { value = try JSONDecoder().decode(DaemonConfiguration.self, from: data) }
        catch let error as DaemonError { throw error }
        catch let error as AuditSettingsError { throw DaemonError.configuration(error.description) }
        catch DecodingError.keyNotFound(let key, let context) {
            let path = (context.codingPath + [key]).map(\.stringValue).joined(separator: ".")
            throw DaemonError.configuration("missing field \(path)")
        } catch DecodingError.typeMismatch(_, let context) {
            throw DaemonError.configuration("wrong type at \(context.codingPath.map(\.stringValue).joined(separator: "."))")
        } catch {
            throw DaemonError.configuration("unreadable document")
        }
        guard value.schemaVersion == 1 else { throw DaemonError.configuration("schemaVersion") }
        for path in [value.stateRoot, value.storageRoot, value.runtimeRoot, value.artifactRoot,
                     value.scratchRoot, value.imageExtractor] + [value.socket, value.brokerHelper].compactMap({ $0 })
        where !path.hasPrefix("/") {
            throw DaemonError.configuration("path is not absolute: \(path)")
        }
        for identifier in [value.imageExtractorIdentifier, value.networkHelperIdentifier,
                           value.brokerHelperIdentifier].compactMap({ $0 })
        where ExecutableIdentity.digest(identifier) == nil {
            throw DaemonError.configuration("a helper identifier is not sha256:<64 hex>: \(identifier)")
        }
        guard !value.workerCodeIdentifier.isEmpty, !value.runtimeTrustKeys.isEmpty,
              (value.maximumActiveConnections ?? 32) > 0 else {
            throw DaemonError.configuration("worker identity, trust keys and connection budget")
        }
        _ = try value.logPolicy()
        do {
            try value.secrets?.validate()
            try value.brokerCredentials?.validate(secrets: value.secrets)
        } catch let error as SecretStoreSettingsError {
            throw DaemonError.configuration(error.description)
        }
        return value
    }

    func logPolicy() throws -> LogSpoolPolicy {
        let settings = logs ?? LogSettings()
        do {
            return try LogSpoolPolicy(
                perRunBytes: Int64(settings.perRunMiB) << 20, totalBytes: Int64(settings.totalMiB) << 20,
                segmentBytes: 1 << 20, ingressBytes: 1 << 20,
                completedRetention: TimeInterval(settings.completedRetentionHours) * 3_600,
                auditRetention: AuditSettings.retention(audit, completedLogHours: settings.completedRetentionHours),
                auditRateLimit: 60)
        } catch {
            throw DaemonError.configuration("logs bounds (perRunMiB >= 2, totalMiB >= perRunMiB)")
        }
    }
}

/// The `logs` object of the documented daemon settings
/// (docs/configuration.md, W07A): all three keys are required when present.
/// Audit rows have their own retention since W08D1 (`audit`).
struct LogSettings: Decodable {
    var perRunMiB = 16
    var totalMiB = 256
    var completedRetentionHours = 24

    enum CodingKeys: String, CodingKey, CaseIterable {
        case perRunMiB, totalMiB, completedRetentionHours
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func bounded(_ key: CodingKeys, _ range: ClosedRange<Int>) throws -> Int {
            let value = try values.decode(Int.self, forKey: key)
            guard range.contains(value) else { throw DaemonError.configuration("logs.\(key.rawValue)") }
            return value
        }
        perRunMiB = try bounded(.perRunMiB, 2...4_096)
        totalMiB = try bounded(.totalMiB, 2...65_536)
        completedRetentionHours = try bounded(.completedRetentionHours, 1...8_760)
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

extension DaemonConfiguration {
    /// The trees no share may overlap (W05B1's Koala roots): state, storage,
    /// runtime, artifacts and scratch; on Linux (L08F1) the secret stores,
    /// their key directories and the directory of this configuration, which
    /// macOS keeps in the Keychain; on macOS (L10G1) the install root's own
    /// entries beside this configuration.
    func privateRoots(configFile: String) -> [String] {
        var roots = [stateRoot, storageRoot, runtimeRoot, artifactRoot, scratchRoot]
        let directory = (configFile as NSString).deletingLastPathComponent
        #if canImport(Darwin)
        // An install keeps manager.json in its root, beside versions/ (the
        // manager's own binary, L9), as `InstallLayout` names them. The data
        // roots are above; the directory itself is not listed, so a share
        // beside a development configuration stays allowed.
        roots += [configFile] + ["versions", "downloads", "logs", "install-state.json"].map {
            (directory as NSString).appendingPathComponent($0)
        }
        #else
        if let secrets, secrets.store == .files {
            roots += [secrets.root, secrets.key.map { ($0 as NSString).deletingLastPathComponent }].compactMap { $0 }
        }
        if let brokerCredentials { roots += [brokerCredentials.root, brokerCredentials.keyDirectory] }
        roots.append(directory)
        #endif
        return roots
    }
}
