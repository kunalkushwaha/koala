import Foundation

public enum ConfigurationDocument: Equatable, Sendable {
    case virtualMachine(VMConfigurationFile)
    case daemon(DaemonConfiguration)
}

public struct ValidatedConfiguration: Equatable, Sendable {
    public let document: ConfigurationDocument
    public let canonicalData: Data
    public let checksStillNeeded: [CreationCheck]
}

public struct ValidatedVMSpec: Equatable, Sendable {
    public let spec: KoalaVMSpec
    public let canonicalData: Data
    public let checksStillNeeded: [CreationCheck]
}

public enum CreationCheck: String, Codable, Equatable, Sendable {
    case imageAndProfileCompatibility
    case runtimeBundleCompatibility
    case hostShareAuthorization
    case namedVolumeAvailability
    case namedSecretAvailability
}

public struct ConfigurationError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: String
    public let pointer: String
    public let message: String

    public init(code: String, pointer: String, message: String) {
        self.code = code
        self.pointer = pointer
        self.message = message
    }

    public var description: String {
        pointer.isEmpty ? "\(code): \(message)" : "\(code) at \(pointer): \(message)"
    }
}

public struct VMConfigurationFile: Codable, Equatable, Sendable {
    public let apiVersion: String
    public let kind: String
    public let spec: KoalaVMSpec
}

public struct DaemonConfiguration: Codable, Equatable, Sendable {
    public let apiVersion: String
    public let kind: String
    public let settings: DaemonSettings
}

public struct DaemonSettings: Codable, Equatable, Sendable {
    public let logs: LogSettings
    public let diskAdmission: DiskAdmissionSettings
}

public struct LogSettings: Codable, Equatable, Sendable {
    public let perRunMiB: Int
    public let totalMiB: Int
    public let completedRetentionHours: Int
}

public struct DiskAdmissionSettings: Codable, Equatable, Sendable {
    public let minimumHostReserveMiB: Int
    public let hostReservePercent: Double
    public let jobGrowthHeadroomMiB: Int
    public let persistentGrowthHeadroomMiB: Int
}

public enum VMConfigurationMode: String, Codable, Equatable, Sendable {
    case job, service, environment
}

public enum VMConfigurationProfile: String, Codable, Equatable, Sendable {
    case lean, full
}

public enum VMImageKind: String, Codable, Equatable, Sendable {
    case oci, catalog
}

public struct KoalaVMSpec: Codable, Equatable, Sendable {
    public let name: String
    public let mode: VMConfigurationMode
    public let profile: VMConfigurationProfile?
    public let image: VMImage
    public let runtime: VMRuntime?
    public let resources: VMResources?
    public let process: VMProcess
    public let network: VMNetwork
    public let shares: [VMShare]
    public let volumes: [VMVolume]
    public let secrets: [VMSecret]
    public let labels: [String: String]
}

public struct VMImage: Codable, Equatable, Sendable {
    public let kind: VMImageKind
    public let reference: String
    public let platform: String
    public let digest: String?
}

public struct VMRuntime: Codable, Equatable, Sendable {
    public let bundleDigest: String
}

public struct VMResources: Codable, Equatable, Sendable {
    public let vcpus: Int
    public let memoryMiB: Int
    public let diskMiB: Int

    public init(vcpus: Int, memoryMiB: Int, diskMiB: Int) {
        self.vcpus = vcpus
        self.memoryMiB = memoryMiB
        self.diskMiB = diskMiB
    }
}

public enum ExecutionTimeout: Equatable, Sendable {
    case omitted
    case unlimited
    case seconds(Int)
}

public struct VMProcess: Codable, Equatable, Sendable {
    public let entrypoint: [String]?
    public let arguments: [String]?
    public let environment: [String: String]?
    public let workingDirectory: String?
    public let user: String?
    public let terminal: Bool?
    public let timeout: ExecutionTimeout

    private enum CodingKeys: String, CodingKey {
        case entrypoint, arguments, environment, workingDirectory, user, terminal, timeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        entrypoint = try values.decodeIfPresent([String].self, forKey: .entrypoint)
        arguments = try values.decodeIfPresent([String].self, forKey: .arguments)
        environment = try values.decodeIfPresent([String: String].self, forKey: .environment)
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory)
        user = try values.decodeIfPresent(String.self, forKey: .user)
        terminal = try values.decodeIfPresent(Bool.self, forKey: .terminal)
        if !values.contains(.timeoutSeconds) { timeout = .omitted }
        else if try values.decodeNil(forKey: .timeoutSeconds) { timeout = .unlimited }
        else { timeout = .seconds(try values.decode(Int.self, forKey: .timeoutSeconds)) }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(entrypoint, forKey: .entrypoint)
        try values.encodeIfPresent(arguments, forKey: .arguments)
        try values.encodeIfPresent(environment, forKey: .environment)
        try values.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        try values.encodeIfPresent(user, forKey: .user)
        try values.encodeIfPresent(terminal, forKey: .terminal)
        switch timeout {
        case .omitted: break
        case .unlimited: try values.encodeNil(forKey: .timeoutSeconds)
        case .seconds(let seconds): try values.encode(seconds, forKey: .timeoutSeconds)
        }
    }
}

public struct VMNetwork: Codable, Equatable, Sendable {
    public let internet: Bool
    public let allow: [VMNetworkGrant]
    public let publish: [VMPublishedPort]

    public init(internet: Bool, allow: [VMNetworkGrant], publish: [VMPublishedPort]) {
        self.internet = internet; self.allow = allow; self.publish = publish
    }
}

public enum VMNetworkGrant: Codable, Equatable, Sendable {
    case hostService(address: String, protocolName: String, ports: [Int])
    case lan(cidr: String, protocolName: String, ports: [Int])
    /// B01A2: the guest reaches `NAME.broker.koala.internal:80`, relayed to
    /// koala-broker under `policy`; `limits` may only tighten the policy's.
    case broker(name: String, policy: String, limits: [String: Int])
    /// W19B: with the internet off, the guest reaches `name` (exact, or
    /// `*.suffix`) on these TCP ports; koala-net checks the address and the
    /// name the connection carries (W19A).
    case domain(name: String, ports: [Int])

    private enum CodingKeys: String, CodingKey { case kind, address, cidr, `protocol`, ports, name, policy, limits }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try values.decode(String.self, forKey: .kind)
        switch kind {
        case "host-service":
            self = .hostService(
                address: try values.decode(String.self, forKey: .address),
                protocolName: try values.decode(String.self, forKey: .protocol),
                ports: try values.decode([Int].self, forKey: .ports))
        case "lan":
            self = .lan(
                cidr: try values.decode(String.self, forKey: .cidr),
                protocolName: try values.decode(String.self, forKey: .protocol),
                ports: try values.decode([Int].self, forKey: .ports))
        case "broker":
            self = .broker(
                name: try values.decode(String.self, forKey: .name),
                policy: try values.decode(String.self, forKey: .policy),
                limits: try values.decodeIfPresent([String: Int].self, forKey: .limits) ?? [:])
        case "domain":
            self = .domain(name: try values.decode(String.self, forKey: .name),
                           ports: try values.decode([Int].self, forKey: .ports))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: values, debugDescription: "unsupported grant kind")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hostService(let address, let protocolName, let ports):
            try values.encode("host-service", forKey: .kind)
            try values.encode(address, forKey: .address)
            try values.encode(protocolName, forKey: .protocol)
            try values.encode(ports, forKey: .ports)
        case .lan(let cidr, let protocolName, let ports):
            try values.encode("lan", forKey: .kind)
            try values.encode(cidr, forKey: .cidr)
            try values.encode(protocolName, forKey: .protocol)
            try values.encode(ports, forKey: .ports)
        case .broker(let name, let policy, let limits):
            try values.encode("broker", forKey: .kind)
            try values.encode(name, forKey: .name)
            try values.encode(policy, forKey: .policy)
            if !limits.isEmpty { try values.encode(limits, forKey: .limits) }
        case .domain(let name, let ports):
            try values.encode("domain", forKey: .kind)
            try values.encode(name, forKey: .name)
            try values.encode(ports, forKey: .ports)
        }
    }
}

/// One inbound publication. Normalization fills `hostAddress` (127.0.0.1)
/// and `scope` (loopback), so a stored spec states its exposure.
public struct VMPublishedPort: Codable, Equatable, Sendable {
    public let `protocol`: String
    public let hostAddress: String
    public let scope: String
    public let hostPort: Int
    public let guestPort: Int

    private enum CodingKeys: String, CodingKey { case `protocol`, hostAddress, scope, hostPort, guestPort }

    public init(protocol: String, hostAddress: String = "127.0.0.1", scope: String = "loopback",
                hostPort: Int, guestPort: Int) {
        self.protocol = `protocol`; self.hostAddress = hostAddress; self.scope = scope
        self.hostPort = hostPort; self.guestPort = guestPort
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.protocol = try values.decode(String.self, forKey: .protocol)
        hostAddress = try values.decodeIfPresent(String.self, forKey: .hostAddress) ?? "127.0.0.1"
        scope = try values.decodeIfPresent(String.self, forKey: .scope) ?? "loopback"
        hostPort = try values.decode(Int.self, forKey: .hostPort)
        guestPort = try values.decode(Int.self, forKey: .guestPort)
    }
}

public struct VMShare: Codable, Equatable, Sendable {
    public let source: String
    public let destination: String
    public let readOnly: Bool
}

public struct VMVolume: Codable, Equatable, Sendable {
    public let name: String
    public let destination: String
    public let readOnly: Bool
}

public enum VMSecret: Codable, Equatable, Sendable {
    case file(name: String, destination: String)
    case environment(name: String, variable: String)

    private enum CodingKeys: String, CodingKey { case name, destination, variable, mode }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try values.decode(String.self, forKey: .mode)
        let name = try values.decode(String.self, forKey: .name)
        switch mode {
        case "file": self = .file(
            name: name, destination: try values.decode(String.self, forKey: .destination))
        case "environment": self = .environment(
            name: name, variable: try values.decode(String.self, forKey: .variable))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .mode, in: values, debugDescription: "unsupported secret mode")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .file(let name, let destination):
            try values.encode(name, forKey: .name)
            try values.encode(destination, forKey: .destination)
            try values.encode("file", forKey: .mode)
        case .environment(let name, let variable):
            try values.encode(name, forKey: .name)
            try values.encode(variable, forKey: .variable)
            try values.encode("environment", forKey: .mode)
        }
    }
}
