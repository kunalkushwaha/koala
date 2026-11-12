import Crypto
import Foundation
import KoalaConfiguration
import KoalaSystem

// S01A2: one normalized VM spec plus a host route snapshot become a session
// contract v2 activation. Everything here is derived from the spec; no guest
// input contributes authority.

/// The environment of one route revision (S01C produces live ones).
public struct NetworkRouteSnapshot: Equatable, Sendable {
    public let routeRevision: UInt64
    /// Connected/VPN routes and private ranges a matching grant may override.
    public let prohibitedPrefixes: [String]
    /// Koala guest/gateway pools, active guests and control endpoints.
    public let protectedPrefixes: [String]
    /// The host's own interface addresses.
    public let hostPrefixes: [String]

    public init(routeRevision: UInt64, prohibitedPrefixes: [String], protectedPrefixes: [String],
                hostPrefixes: [String]) {
        self.routeRevision = routeRevision; self.prohibitedPrefixes = prohibitedPrefixes
        self.protectedPrefixes = protectedPrefixes; self.hostPrefixes = hostPrefixes
    }
}

public struct NetworkPolicyError: Error, Equatable, Sendable, CustomStringConvertible {
    public let pointer: String
    public let reason: String
    public var description: String { "\(pointer): \(reason)" }
}

/// A host-service alias as shown by `inspect`.
public struct NetworkAliasView: Codable, Equatable, Sendable {
    public let name: String
    public let guestAddress: String
    public let finalAddress: String
    public let grants: [String]   // "tcp/8080", sorted
}

/// B01A2: a broker grant after compilation: its alias, plus what the manager
/// attaches it to in koala-broker.
public struct NetworkBrokerGrant: Equatable, Sendable {
    public let name: String
    public let dnsName: String
    public let guestAddress: String
    public let policy: String
    public let limits: [String: Int]
}

public struct CompiledNetworkPolicy: Equatable, Sendable {
    public let internet: Bool
    public let grants: [NetworkGrant]
    public let aliases: [NetworkAlias]
    public let aliasViews: [NetworkAliasView]
    /// Inbound listeners in spec order (S01B1).
    public let publish: [NetworkPublishedPort]
    /// Broker grants in spec order (B01A2).
    public var brokers: [NetworkBrokerGrant] = []
    /// W19B: domain grants, one per name and port, in spec order.
    public var domains: [NetworkDomain] = []
    /// `sha256:` over the user policy only (internet, grants, aliases and,
    /// when present, publication).
    public let digest: String

    public func activation(
        vmId: String, runId: String, specGeneration: UInt64, routes: NetworkRouteSnapshot,
        guest: NetworkEndpoint, gateway: NetworkEndpoint, quotas: NetworkQuotas
    ) -> NetworkActivation {
        NetworkActivation(
            vmId: vmId, runId: runId, specGeneration: specGeneration, routeRevision: routes.routeRevision,
            policyDigest: digest, internet: internet, guest: guest, gateway: gateway,
            prohibitedPrefixes: routes.prohibitedPrefixes, protectedPrefixes: routes.protectedPrefixes,
            hostPrefixes: routes.hostPrefixes, grants: grants, aliases: aliases, quotas: quotas,
            publish: publish, brokers: brokers.map { NetworkBrokerAlias(name: $0.name, guestAddress: $0.guestAddress) },
            domains: domains)
    }
}

public enum NetworkPolicyCompiler {
    /// Host-service aliases live in 198.19.0.0/24: host-n.koala.internal is
    /// 198.19.0.n, so at most 254 distinct host-service addresses.
    public static let aliasPrefix: (UInt32, Int) = (0xC613_0000, 24)
    public static let maximumAliases = 254
    static let neverGrantable = ["0.0.0.0/8", "169.254.0.0/16", "224.0.0.0/4", "240.0.0.0/4"]

    /// Compiles the user policy. `routes` supplies the protected set that
    /// grants may never name; the result does not otherwise depend on it.
    public static func compile(_ network: VMNetwork, routes: NetworkRouteSnapshot) throws
        -> CompiledNetworkPolicy {
        let protected = try (neverGrantable + routes.protectedPrefixes).map { raw -> Prefix in
            guard let prefix = Prefix(raw) else {
                throw NetworkPolicyError(pointer: "/routes/protectedPrefixes", reason: "invalid prefix \(raw)")
            }
            return prefix.masked
        }
        let loopback = Prefix("127.0.0.0/8")!
        var grants: [NetworkGrant] = []
        var exact: Set<String> = []
        var lans: [(Prefix, NetworkProtocol, UInt16, String)] = []
        var hosts: [(UInt32, NetworkProtocol, UInt16, String)] = []
        var aliasOrder: [UInt32] = []
        var brokerEntries: [(name: String, policy: String, limits: [String: Int], pointer: String)] = []
        var domains: [NetworkDomain] = []
        for (index, entry) in network.allow.enumerated() {
            let pointer = "/network/allow/\(index)"
            let protocolName: String, ports: [Int]
            switch entry {
            case .hostService(_, let name, let values), .lan(_, let name, let values):
                protocolName = name; ports = values
            case .broker(let name, let policy, let limits):
                guard brokerEntries.count < 8 else {
                    throw NetworkPolicyError(pointer: pointer, reason: "at most 8 broker grants")
                }
                guard !brokerEntries.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
                    throw NetworkPolicyError(pointer: pointer + "/name", reason: "duplicate broker grant name")
                }
                brokerEntries.append((name, policy, limits, pointer))
                continue
            case .domain(let name, let values):
                // W19B: the parser's rules, repeated so the compiler never
                // sends what koala-net would refuse.
                guard !network.internet else {
                    throw NetworkPolicyError(pointer: pointer, reason: "domain grants need the internet off")
                }
                guard DomainName.isValidGrant(name) else {
                    throw NetworkPolicyError(pointer: pointer + "/name", reason: "not a canonical host name")
                }
                guard !values.isEmpty, values.allSatisfy({ (1...65_535).contains($0) }), Set(values).count == values.count
                else { throw NetworkPolicyError(pointer: pointer + "/ports", reason: "ports must be distinct, 1-65535") }
                for port in values {
                    let domain = NetworkDomain(name: name, port: UInt16(port))
                    guard !domains.contains(domain) else {
                        throw NetworkPolicyError(pointer: pointer, reason: "duplicate domain grant")
                    }
                    domains.append(domain)
                }
                guard domains.count <= DomainName.maximumPairs else {
                    throw NetworkPolicyError(pointer: pointer, reason: "more than \(DomainName.maximumPairs) domain grants")
                }
                continue
            }
            guard let proto = NetworkProtocol(rawValue: protocolName) else {
                throw NetworkPolicyError(pointer: pointer + "/protocol", reason: "unsupported protocol")
            }
            guard !ports.isEmpty, ports.allSatisfy({ (1...65_535).contains($0) }),
                  Set(ports).count == ports.count else {
                throw NetworkPolicyError(pointer: pointer + "/ports", reason: "ports must be distinct, 1-65535")
            }
            switch entry {
            case .hostService(let raw, _, _):
                guard let address = IPv4.parse(raw) else {
                    throw NetworkPolicyError(pointer: pointer + "/address",
                                             reason: "host-service addresses are dotted-quad IPv4 literals")
                }
                if protected.contains(where: { $0.contains(address) }) {
                    throw NetworkPolicyError(pointer: pointer + "/address", reason: "the address is protected")
                }
                if !aliasOrder.contains(address) { aliasOrder.append(address) }
                for port in ports.map(UInt16.init) {
                    let key = "h:\(proto.rawValue):\(address):\(port)"
                    guard exact.insert(key).inserted else {
                        throw NetworkPolicyError(pointer: pointer, reason: "duplicate grant")
                    }
                    hosts.append((address, proto, port, pointer))
                    grants.append(NetworkGrant(protocolName: proto, address: IPv4.format(address), port: port))
                }
            case .broker, .domain:
                continue  // handled above
            case .lan(let raw, _, _):
                guard let prefix = Prefix(raw), prefix.isCanonical else {
                    throw NetworkPolicyError(pointer: pointer + "/cidr",
                                             reason: "LAN grants are canonical IPv4 CIDRs (no host bits)")
                }
                guard prefix.length >= 8 else {
                    throw NetworkPolicyError(pointer: pointer + "/cidr", reason: "LAN grants are /8 or narrower")
                }
                if let forbidden = (protected + [loopback]).first(where: { $0.overlaps(prefix) }) {
                    throw NetworkPolicyError(pointer: pointer + "/cidr",
                                             reason: "overlaps \(forbidden.description), which no grant may name")
                }
                for port in ports.map(UInt16.init) {
                    if lans.contains(where: { $0.1 == proto && $0.2 == port && $0.0.overlaps(prefix) }) {
                        throw NetworkPolicyError(pointer: pointer, reason: "overlaps another LAN grant")
                    }
                    lans.append((prefix, proto, port, pointer))
                    grants.append(.lan(protocolName: proto, cidr: prefix.description, port: port))
                }
            }
        }
        // One destination, one authorizing grant.
        for host in hosts where lans.contains(where: { $0.1 == host.1 && $0.2 == host.2 && $0.0.contains(host.0) }) {
            throw NetworkPolicyError(pointer: host.3, reason: "also covered by a LAN grant")
        }
        guard aliasOrder.count + brokerEntries.count <= maximumAliases else {
            throw NetworkPolicyError(pointer: "/network/allow", reason: "more than \(maximumAliases) host-service addresses")
        }
        var aliases: [NetworkAlias] = []
        var views: [NetworkAliasView] = []
        for (offset, address) in aliasOrder.enumerated() {
            let name = "host-\(offset + 1).koala.internal"
            let guest = IPv4.format(aliasPrefix.0 | UInt32(offset + 1))
            let final = IPv4.format(address)
            aliases.append(NetworkAlias(name: name, guestAddress: guest, finalAddress: final))
            views.append(NetworkAliasView(
                name: name, guestAddress: guest, finalAddress: final,
                grants: hosts.filter { $0.0 == address }.map { "\($0.1.rawValue)/\($0.2)" }.sorted()))
        }
        // Broker aliases follow the host aliases in the same pool.
        let brokers = brokerEntries.enumerated().map { offset, entry in
            NetworkBrokerGrant(
                name: entry.name, dnsName: entry.name.lowercased() + ".broker.koala.internal",
                guestAddress: IPv4.format(aliasPrefix.0 | UInt32(aliasOrder.count + offset + 1)),
                policy: entry.policy, limits: entry.limits)
        }
        let publish = try compilePublish(network.publish)
        var compiled = CompiledNetworkPolicy(
            internet: network.internet, grants: grants, aliases: aliases, aliasViews: views, publish: publish,
            digest: digest(internet: network.internet, grants: grants, aliases: aliases, publish: publish,
                           brokers: brokers, domains: domains))
        compiled.brokers = brokers
        compiled.domains = domains
        return compiled
    }

    /// S01B1: the parser's publication rules, repeated so the compiler never
    /// emits a listener the spec could not have allowed.
    static func compilePublish(_ entries: [VMPublishedPort]) throws -> [NetworkPublishedPort] {
        guard entries.count <= 64 else {
            throw NetworkPolicyError(pointer: "/network/publish", reason: "at most 64 published ports")
        }
        var result: [NetworkPublishedPort] = []
        for (index, entry) in entries.enumerated() {
            let pointer = "/network/publish/\(index)"
            guard let proto = NetworkProtocol(rawValue: entry.protocol) else {
                throw NetworkPolicyError(pointer: pointer + "/protocol", reason: "unsupported protocol")
            }
            guard let scope = NetworkPublishScope(rawValue: entry.scope) else {
                throw NetworkPolicyError(pointer: pointer + "/scope", reason: "unsupported scope")
            }
            guard (0...65_535).contains(entry.hostPort), (1...65_535).contains(entry.guestPort) else {
                throw NetworkPolicyError(pointer: pointer, reason: "ports out of range")
            }
            let address = entry.hostAddress
            let loopback = address == "::1" || IPv4.parse(address).map { $0 >> 24 == 127 } == true
            switch scope {
            case .loopback:
                guard loopback else {
                    throw NetworkPolicyError(pointer: pointer + "/hostAddress",
                                             reason: "a non-loopback address requires scope lan")
                }
            case .lan:
                guard let value = IPv4.parse(address), !loopback else {
                    throw NetworkPolicyError(pointer: pointer + "/hostAddress",
                                             reason: "scope lan takes a non-loopback IPv4 address")
                }
                if value != 0, neverGrantable.contains(where: { Prefix($0)!.contains(value) }) {
                    throw NetworkPolicyError(pointer: pointer + "/hostAddress",
                                             reason: "not a bindable unicast address")
                }
            }
            let port = NetworkPublishedPort(protocolName: proto, scope: scope, hostAddress: address,
                                            hostPort: UInt16(entry.hostPort), guestPort: UInt16(entry.guestPort))
            if port.hostPort != 0, let earlier = result.firstIndex(where: {
                $0.protocolName == proto && $0.hostPort == port.hostPort
                    && ($0.hostAddress == address || ($0.hostAddress != "::1" && address != "::1"
                        && ($0.hostAddress == "0.0.0.0" || address == "0.0.0.0")))
            }) {
                throw NetworkPolicyError(pointer: pointer, reason: "overlaps /network/publish/\(earlier)")
            }
            result.append(port)
        }
        return result
    }

    /// Canonical JSON of the user policy: sorted keys and grants.
    static func digest(internet: Bool, grants: [NetworkGrant], aliases: [NetworkAlias],
                       publish: [NetworkPublishedPort] = [], brokers: [NetworkBrokerGrant] = [],
                       domains: [NetworkDomain] = []) -> String {
        // Sorted by an explicit key: dictionary descriptions are unordered.
        let canonicalGrants = grants.sorted {
            ($0.kind.rawValue, $0.protocolName.rawValue, $0.address ?? "", $0.cidr ?? "", $0.port)
                < ($1.kind.rawValue, $1.protocolName.rawValue, $1.address ?? "", $1.cidr ?? "", $1.port)
        }.map { grant -> [String: Any] in
            var object: [String: Any] = ["kind": grant.kind.rawValue, "protocol": grant.protocolName.rawValue,
                                         "port": Int(grant.port)]
            if let address = grant.address { object["address"] = address }
            if let cidr = grant.cidr { object["cidr"] = cidr }
            return object
        }
        var document: [String: Any] = [
            "version": 1, "internet": internet, "grants": canonicalGrants,
            "aliases": aliases.map { ["name": $0.name, "guestAddress": $0.guestAddress, "finalAddress": $0.finalAddress] },
        ]
        // Absent when empty, so policies without publication keep their digest.
        if !publish.isEmpty {
            document["publish"] = publish.map {
                ["protocol": $0.protocolName.rawValue, "scope": $0.scope.rawValue, "hostAddress": $0.hostAddress,
                 "hostPort": Int($0.hostPort), "guestPort": Int($0.guestPort)] as [String: Any]
            }
        }
        // B01A2: likewise absent when there are no broker grants.
        if !brokers.isEmpty {
            document["brokers"] = brokers.map {
                ["name": $0.name, "guestAddress": $0.guestAddress, "policy": $0.policy, "limits": $0.limits]
                    as [String: Any]
            }
        }
        // W19B: likewise absent when there are no domain grants.
        if !domains.isEmpty {
            document["domains"] = domains.sorted { ($0.name, $0.port) < ($1.name, $1.port) }
                .map { ["name": $0.name, "port": Int($0.port)] as [String: Any] }
        }
        let data = (try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])) ?? Data()
        return "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A dotted-quad IPv4 literal: four decimal octets, no leading zeros.
enum IPv4 {
    static func parse(_ raw: String) -> UInt32? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  part == "0" || part.first != "0", let octet = UInt32(part), octet <= 255 else { return nil }
            value = value << 8 | octet
        }
        return value
    }

    static func format(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xff) }.joined(separator: ".")
    }
}

struct Prefix: Equatable {
    let address: UInt32
    let length: Int

    init?(_ raw: String) {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let address = IPv4.parse(String(parts[0])),
              parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), parts[1].count <= 2,
              parts[1] == "0" || parts[1].first != "0",
              let length = Int(parts[1]), (0...32).contains(length) else { return nil }
        self.address = address; self.length = length
    }

    init(address: UInt32, length: Int) { self.address = address; self.length = length }

    var mask: UInt32 { length == 0 ? 0 : ~UInt32(0) << UInt32(32 - length) }
    var masked: Prefix { Prefix(address: address & mask, length: length) }
    var isCanonical: Bool { address & ~mask == 0 }
    func contains(_ other: UInt32) -> Bool { other & mask == address & mask }
    func overlaps(_ other: Prefix) -> Bool {
        let shorter = min(length, other.length)
        let common: UInt32 = shorter == 0 ? 0 : ~UInt32(0) << UInt32(32 - shorter)
        return address & common == other.address & common
    }
    var description: String { "\(IPv4.format(address))/\(length)" }
}
