import Foundation

/// S01C1: the host's IPv4 routing environment, normalized into the three
/// prefix classes a session's helper enforces. It carries no user permission.

/// One IPv4 route from the kernel table.
public struct HostRouteEntry: Equatable, Sendable {
    public let destination: UInt32
    public let prefixLength: Int
    public let flags: Int32
    public let interface: String
    public init(destination: UInt32, prefixLength: Int, flags: Int32, interface: String) {
        self.destination = destination; self.prefixLength = prefixLength
        self.flags = flags; self.interface = interface
    }
}

/// One IPv4 interface address.
public struct HostInterfaceAddress: Equatable, Sendable {
    public let interface: String
    public let address: UInt32
    public let mask: UInt32
    public init(interface: String, address: UInt32, mask: UInt32) {
        self.interface = interface; self.address = address; self.mask = mask
    }
}

/// The normalized classification (a snapshot without its revision).
public struct HostRouteClassification: Equatable, Sendable {
    public let prohibitedPrefixes: [String]
    public let protectedPrefixes: [String]
    public let hostPrefixes: [String]
    /// Interfaces whose routes are VPN-like (utun, ipsec, ppp): diagnostics only.
    public let vpnInterfaces: [String]
}

extension HostRouteClassification {
    /// The Koala guest/gateway pool: the one definition (L01C5).
    public static let protectedPool = ["192.168.127.0/24"]

    /// L01C5: a host with no route observer yet (Linux until L06). Nothing
    /// is known to be prohibited or host-reachable, so sessions start
    /// `uncertain`, with new host dials suspended.
    public static let unobserved = HostRouteClassification(
        prohibitedPrefixes: [], protectedPrefixes: protectedPool, hostPrefixes: [], vpnInterfaces: [])
}

/// Assigns monotonic revisions. A revision advances on a normalized change,
/// and always after uncertainty, because suspended sessions resume only at a
/// strictly newer revision.
public struct HostRouteRevisions: Sendable {
    public private(set) var current: NetworkRouteSnapshot
    private var classification: HostRouteClassification?

    public init(initial: HostRouteClassification) {
        classification = initial
        current = NetworkRouteSnapshot(
            routeRevision: 1, prohibitedPrefixes: initial.prohibitedPrefixes,
            protectedPrefixes: initial.protectedPrefixes, hostPrefixes: initial.hostPrefixes)
    }

    public mutating func next(_ value: HostRouteClassification, afterUncertainty: Bool) -> NetworkRouteSnapshot? {
        guard afterUncertainty || value != classification else { return nil }
        classification = value
        current = NetworkRouteSnapshot(
            routeRevision: current.routeRevision + 1, prohibitedPrefixes: value.prohibitedPrefixes,
            protectedPrefixes: value.protectedPrefixes, hostPrefixes: value.hostPrefixes)
        return current
    }
}

public enum HostRouteEvent: Equatable, Sendable {
    /// The environment is unknown: suspend before any new host dial.
    case uncertain(String)
    /// A complete snapshot at a newer revision.
    case snapshot(NetworkRouteSnapshot)
}
