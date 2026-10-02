import Foundation

public enum NetworkProviderError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidActivation(String)
    case resourceExhausted(String)
    case staleHandle
    case invalidPhase(String)
    case helperFailed(String)
    case protocolViolation(String)
    case system(String, Int32)

    public var description: String {
        switch self {
        case .invalidActivation(let value): "invalid network activation: \(value)"
        case .resourceExhausted(let value): "network resource exhausted: \(value)"
        case .staleHandle: "network session handle is stale"
        case .invalidPhase(let value): "invalid network session phase: \(value)"
        case .helperFailed(let value): "network helper failed: \(value)"
        case .protocolViolation(let value): "network protocol violation: \(value)"
        case .system(let operation, let code): "\(operation): POSIX error \(code)"
        }
    }
}

public enum NetworkProtocol: String, Codable, Sendable { case tcp, udp }

public struct NetworkEndpoint: Codable, Equatable, Sendable {
    public let ipv4: String
    public let mac: String
    public init(ipv4: String, mac: String) { self.ipv4 = ipv4; self.mac = mac }
}

public struct NetworkGrant: Codable, Equatable, Sendable {
    public let protocolName: NetworkProtocol
    public let address: String
    public let port: UInt16
    enum CodingKeys: String, CodingKey { case protocolName = "protocol", address, port }
    public init(protocolName: NetworkProtocol, address: String, port: UInt16) {
        self.protocolName = protocolName; self.address = address; self.port = port
    }
}

public struct NetworkAlias: Codable, Equatable, Sendable {
    public let name: String
    public let guestAddress: String
    public let finalAddress: String
    public init(name: String, guestAddress: String, finalAddress: String) {
        self.name = name; self.guestAddress = guestAddress; self.finalAddress = finalAddress
    }
}

public struct NetworkQuotas: Codable, Equatable, Sendable {
    public let maxFlows: Int
    public let maxPendingDials: Int
    public init(maxFlows: Int, maxPendingDials: Int) {
        self.maxFlows = maxFlows; self.maxPendingDials = maxPendingDials
    }
}

public struct NetworkDescriptorRoles: Codable, Equatable, Sendable {
    public let packetSocket: Int
    public let networkLifecycle: Int
    enum CodingKeys: String, CodingKey {
        case packetSocket = "packet-socket"
        case networkLifecycle = "network-lifecycle"
    }
    public init(packetSocket: Int = 3, networkLifecycle: Int = 4) {
        self.packetSocket = packetSocket; self.networkLifecycle = networkLifecycle
    }
}

public struct NetworkActivation: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let policySchemaVersion: Int
    public let vmId: String
    public let runId: String
    public let specGeneration: UInt64
    public let routeRevision: UInt64
    public let policyDigest: String
    public let guest: NetworkEndpoint
    public let gateway: NetworkEndpoint
    public let prohibitedPrefixes: [String]
    public let grants: [NetworkGrant]
    public let aliases: [NetworkAlias]
    public let quotas: NetworkQuotas
    public let descriptors: NetworkDescriptorRoles

    public init(
        vmId: String, runId: String, specGeneration: UInt64, routeRevision: UInt64,
        policyDigest: String, guest: NetworkEndpoint, gateway: NetworkEndpoint,
        prohibitedPrefixes: [String], grants: [NetworkGrant], aliases: [NetworkAlias],
        quotas: NetworkQuotas
    ) {
        self.schemaVersion = 1; self.policySchemaVersion = 1
        self.vmId = vmId; self.runId = runId; self.specGeneration = specGeneration
        self.routeRevision = routeRevision; self.policyDigest = policyDigest
        self.guest = guest; self.gateway = gateway
        self.prohibitedPrefixes = prohibitedPrefixes; self.grants = grants
        self.aliases = aliases; self.quotas = quotas
        self.descriptors = NetworkDescriptorRoles()
    }
}

public struct NetworkSessionHandle: Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public final class NetworkPacketEndpoint: @unchecked Sendable {
    public let fileHandle: FileHandle
    init(descriptor: Int32) { fileHandle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
}

public struct NetworkSessionOpenResult: Sendable {
    public let handle: NetworkSessionHandle
    public let packetEndpoint: NetworkPacketEndpoint
    public let helperPID: Int32
}

public enum NetworkSessionPhase: String, Codable, Sendable {
    case opened, active, suspended, failed
}

public struct NetworkSessionObservation: Codable, Equatable, Sendable {
    public let handle: NetworkSessionHandle
    public let runId: String
    public let helperPID: Int32
    public let phase: NetworkSessionPhase
    public let helperAlive: Bool
    public let lastSequence: UInt64
    public let routeRevision: UInt64
    public let activeFlows: Int
    public let openedFlows: UInt64
    public let closedFlows: UInt64
    public let denialEvents: UInt64
    public let failure: String?
}

public struct NetworkProviderLimits: Equatable, Sendable {
    public let maxSessions: Int
    public let maxAggregateFlows: Int
    public let maxAggregatePendingDials: Int
    public let maxAggregateSocketBytes: Int
    public let maxAggregateDescriptors: Int
    public let packetSendBytes: Int32
    public let packetReceiveBytes: Int32
    public init(
        maxSessions: Int = 64, maxAggregateFlows: Int = 32_768,
        maxAggregatePendingDials: Int = 2_048,
        maxAggregateSocketBytes: Int = 320 * 1024 * 1024,
        maxAggregateDescriptors: Int = 320,
        packetSendBytes: Int32 = 1 << 20, packetReceiveBytes: Int32 = 4 << 20
    ) {
        self.maxSessions = maxSessions; self.maxAggregateFlows = maxAggregateFlows
        self.maxAggregatePendingDials = maxAggregatePendingDials
        self.maxAggregateSocketBytes = maxAggregateSocketBytes
        self.maxAggregateDescriptors = maxAggregateDescriptors
        self.packetSendBytes = packetSendBytes; self.packetReceiveBytes = packetReceiveBytes
    }
}

public protocol NetworkSessionProvider: Sendable {
    func openSession(_ activation: NetworkActivation) async throws -> NetworkSessionOpenResult
    func activate(_ handle: NetworkSessionHandle) async throws -> NetworkSessionObservation
    func observe(_ handle: NetworkSessionHandle) async throws -> NetworkSessionObservation
    func suspendEgress(_ handle: NetworkSessionHandle, reason: String) async throws -> NetworkSessionObservation
    func resumeEgress(
        _ handle: NetworkSessionHandle, routeRevision: UInt64,
        prohibitedPrefixes: [String], policyDigest: String
    ) async throws -> NetworkSessionObservation
    func closeSession(_ handle: NetworkSessionHandle) async throws
}
