import Foundation
import KoalaSystem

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

public enum NetworkGrantKind: String, Codable, Sendable {
    case hostService = "host-service"
    case lan
}

/// One explicit destination grant (contract v2): a host-service grant names
/// one final address, a LAN grant a canonical IPv4 CIDR.
public struct NetworkGrant: Codable, Equatable, Sendable {
    public let kind: NetworkGrantKind
    public let protocolName: NetworkProtocol
    public let address: String?
    public let cidr: String?
    public let port: UInt16
    enum CodingKeys: String, CodingKey { case kind, protocolName = "protocol", address, cidr, port }

    /// A host-service grant.
    public init(protocolName: NetworkProtocol, address: String, port: UInt16) {
        self.kind = .hostService; self.protocolName = protocolName
        self.address = address; self.cidr = nil; self.port = port
    }

    public static func lan(protocolName: NetworkProtocol, cidr: String, port: UInt16) -> NetworkGrant {
        NetworkGrant(kind: .lan, protocolName: protocolName, address: nil, cidr: cidr, port: port)
    }

    init(kind: NetworkGrantKind, protocolName: NetworkProtocol, address: String?, cidr: String?, port: UInt16) {
        self.kind = kind; self.protocolName = protocolName; self.address = address
        self.cidr = cidr; self.port = port
    }
}

public struct NetworkDNSBounds: Codable, Equatable, Sendable {
    public let maxAnswers: Int
    public let queryTimeoutMilliseconds: Int
    public let maxConcurrentLookups: Int
    public init(maxAnswers: Int = 64, queryTimeoutMilliseconds: Int = 3_000, maxConcurrentLookups: Int = 16) {
        self.maxAnswers = maxAnswers; self.queryTimeoutMilliseconds = queryTimeoutMilliseconds
        self.maxConcurrentLookups = maxConcurrentLookups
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

public enum NetworkPublishScope: String, Codable, Sendable { case loopback, lan }

/// One inbound listener (S01B1). In an activation `hostPort` 0 asks the
/// kernel for a port; in an observation it is the port actually bound.
public struct NetworkPublishedPort: Codable, Equatable, Sendable {
    public let protocolName: NetworkProtocol
    public let scope: NetworkPublishScope
    public let hostAddress: String
    public let hostPort: UInt16
    public let guestPort: UInt16
    enum CodingKeys: String, CodingKey { case protocolName = "protocol", scope, hostAddress, hostPort, guestPort }
    public init(protocolName: NetworkProtocol, scope: NetworkPublishScope, hostAddress: String,
                hostPort: UInt16, guestPort: UInt16) {
        self.protocolName = protocolName; self.scope = scope; self.hostAddress = hostAddress
        self.hostPort = hostPort; self.guestPort = guestPort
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
    /// B01A2: the koala-broker channel, present exactly when there are brokers.
    public let brokerChannel: Int?
    enum CodingKeys: String, CodingKey {
        case packetSocket = "packet-socket"
        case networkLifecycle = "network-lifecycle"
        case brokerChannel = "broker-channel"
    }
    public init(packetSocket: Int = 3, networkLifecycle: Int = 4, brokerChannel: Int? = nil) {
        self.packetSocket = packetSocket; self.networkLifecycle = networkLifecycle
        self.brokerChannel = brokerChannel
    }
}

/// B01A2: a broker grant's alias, as the helper sees it.
public struct NetworkBrokerAlias: Codable, Equatable, Sendable {
    public let name: String
    public let guestAddress: String
    public init(name: String, guestAddress: String) { self.name = name; self.guestAddress = guestAddress }
}

/// W19B: one domain grant name and port, as koala-net's activation has it (W19A).
public struct NetworkDomain: Codable, Equatable, Sendable {
    public let name: String
    public let port: UInt16
    public init(name: String, port: UInt16) { self.name = name; self.port = port }
}

public struct NetworkActivation: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let policySchemaVersion: Int
    public let vmId: String
    public let runId: String
    public let specGeneration: UInt64
    public let routeRevision: UInt64
    public let policyDigest: String
    public let internet: Bool
    public let guest: NetworkEndpoint
    public let gateway: NetworkEndpoint
    /// Routes and private ranges a matching grant may override.
    public let prohibitedPrefixes: [String]
    /// Koala guest/gateway pools, active guests and control endpoints:
    /// never reachable through any grant.
    public let protectedPrefixes: [String]
    /// The host's own addresses: reachable only by an exact host-service grant.
    public let hostPrefixes: [String]
    public let grants: [NetworkGrant]
    public let aliases: [NetworkAlias]
    public let dns: NetworkDNSBounds
    public let quotas: NetworkQuotas
    public let publish: [NetworkPublishedPort]
    /// B01A2: omitted when there are none, so existing activations are unchanged.
    public let brokers: [NetworkBrokerAlias]?
    /// W19B: omitted when there are none, so existing activations are unchanged.
    public let domains: [NetworkDomain]?
    public let descriptors: NetworkDescriptorRoles

    public init(
        vmId: String, runId: String, specGeneration: UInt64, routeRevision: UInt64,
        policyDigest: String, internet: Bool = true, guest: NetworkEndpoint, gateway: NetworkEndpoint,
        prohibitedPrefixes: [String], protectedPrefixes: [String] = [], hostPrefixes: [String] = [],
        grants: [NetworkGrant], aliases: [NetworkAlias], dns: NetworkDNSBounds = NetworkDNSBounds(),
        quotas: NetworkQuotas, publish: [NetworkPublishedPort] = [], brokers: [NetworkBrokerAlias] = [],
        domains: [NetworkDomain] = []
    ) {
        self.schemaVersion = 2; self.policySchemaVersion = 2
        self.vmId = vmId; self.runId = runId; self.specGeneration = specGeneration
        self.routeRevision = routeRevision; self.policyDigest = policyDigest
        self.internet = internet
        self.guest = guest; self.gateway = gateway
        self.prohibitedPrefixes = prohibitedPrefixes; self.protectedPrefixes = protectedPrefixes
        self.hostPrefixes = hostPrefixes; self.grants = grants
        self.aliases = aliases; self.dns = dns; self.quotas = quotas; self.publish = publish
        self.brokers = brokers.isEmpty ? nil : brokers
        self.domains = domains.isEmpty ? nil : domains
        self.descriptors = NetworkDescriptorRoles(brokerChannel: brokers.isEmpty ? nil : 5)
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
    /// The listeners the helper bound before ready, with actual ports.
    public let published: [NetworkPublishedPort]
    /// W17C: the guest NIC's totals from the helper's last `counters` event.
    public var counters: NetworkCounters = .zero
}

/// W17C: what the guest sent and received through koala-net's virtual NIC.
public struct NetworkCounters: Codable, Equatable, Sendable {
    public var guestSentBytes: UInt64
    public var guestReceivedBytes: UInt64
    public var guestSentPackets: UInt64
    public var guestReceivedPackets: UInt64
    public static let zero = NetworkCounters(
        guestSentBytes: 0, guestReceivedBytes: 0, guestSentPackets: 0, guestReceivedPackets: 0)

    /// A `counters` event's detail: exactly the four totals, whole numbers
    /// up to 2^53 − 1, none below `previous`'s. Nil for anything else.
    static func parse(_ detail: Any?, after previous: NetworkCounters) -> NetworkCounters? {
        let keys = ["guestSentBytes", "guestReceivedBytes", "guestSentPackets", "guestReceivedPackets"]
        guard let detail = detail as? [String: Any], Set(detail.keys) == Set(keys) else { return nil }
        var values: [UInt64] = []
        for key in keys {
            guard let number = detail[key] as? NSNumber, !isBooleanNumber(number),
                  let value = UInt64(number.stringValue), value <= (1 << 53) - 1 else { return nil }
            values.append(value)
        }
        let next = NetworkCounters(
            guestSentBytes: values[0], guestReceivedBytes: values[1],
            guestSentPackets: values[2], guestReceivedPackets: values[3])
        guard next.guestSentBytes >= previous.guestSentBytes,
              next.guestReceivedBytes >= previous.guestReceivedBytes,
              next.guestSentPackets >= previous.guestSentPackets,
              next.guestReceivedPackets >= previous.guestReceivedPackets else { return nil }
        return next
    }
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
    /// B01A2b: with broker grants, `brokerChannel` is the helper's end of the
    /// run's koala-broker channel, inherited by the helper as FD 5. The
    /// provider duplicates it; the caller keeps ownership of its descriptor.
    func openSession(_ activation: NetworkActivation, brokerChannel: Int32?) async throws -> NetworkSessionOpenResult
    func activate(_ handle: NetworkSessionHandle) async throws -> NetworkSessionObservation
    func observe(_ handle: NetworkSessionHandle) async throws -> NetworkSessionObservation
    func suspendEgress(_ handle: NetworkSessionHandle, reason: String) async throws -> NetworkSessionObservation
    /// A new route revision's environment: all three prefix classes.
    func resumeEgress(
        _ handle: NetworkSessionHandle, routeRevision: UInt64,
        prohibitedPrefixes: [String], protectedPrefixes: [String], hostPrefixes: [String],
        policyDigest: String
    ) async throws -> NetworkSessionObservation
    func closeSession(_ handle: NetworkSessionHandle) async throws
}

extension NetworkSessionProvider {
    /// Providers without broker support refuse any broker channel.
    public func openSession(_ activation: NetworkActivation, brokerChannel: Int32?) async throws
        -> NetworkSessionOpenResult {
        guard brokerChannel == nil, (activation.brokers ?? []).isEmpty else {
            throw NetworkProviderError.invalidActivation("this provider does not support broker grants")
        }
        return try await openSession(activation)
    }
}
