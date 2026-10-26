import Foundation
#if canImport(Darwin)
import Darwin
#endif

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

    /// L01C5: a host with no route observer. Nothing is known to be
    /// prohibited or host-reachable, so sessions start `uncertain`, with new
    /// host dials suspended. (Linux observes routes since L06E.)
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

/// S01C1, L06E: interfaces and routes to the three prefix classes. Shared;
/// only which routes count, and the VPN interface names, differ by host.
public enum HostRouteClassifier {
    /// The Koala guest/gateway pool.
    public static let protectedPrefixes = HostRouteClassification.protectedPool

    #if canImport(Darwin)
    /// Interfaces whose routes are VPN-like (diagnostics only).
    static let vpnInterfacePrefixes = ["utun", "ipsec", "ppp"]

    /// An up route that is not cloned, link-layer, broadcast or multicast.
    static func counts(_ route: HostRouteEntry) -> Bool {
        route.flags & RTF_UP != 0
            && route.flags & (RTF_WASCLONED | RTF_LLINFO | RTF_BROADCAST | RTF_MULTICAST) == 0
    }
    #else
    /// L06E: Linux names for the same (tunnels, WireGuard, Tailscale, PPP).
    static let vpnInterfacePrefixes = ["tun", "wg", "ppp", "tailscale", "vti", "ipsec"]

    /// `flags` on Linux: the scanner sets this for a unicast route outside
    /// the `local` table (HostRoutesLinux.swift).
    public static let linuxUsableRoute: Int32 = 1

    static func counts(_ route: HostRouteEntry) -> Bool { route.flags & linuxUsableRoute != 0 }
    #endif

    public static func classify(
        interfaces: [HostInterfaceAddress], routes: [HostRouteEntry]
    ) -> HostRouteClassification {
        var hosts: Set<String> = [], prohibited: Set<String> = [], vpn: Set<String> = []
        let local = Set(interfaces.map(\.address))
        for item in interfaces where !ignored(item.address) {
            hosts.insert("\(format(item.address))/32")
            let length = item.mask.nonzeroBitCount
            if length >= 8 && length < 32 {
                prohibited.insert("\(format(item.address & item.mask))/\(length)")
            }
        }
        for route in routes {
            guard counts(route), (1...32).contains(route.prefixLength) else { continue }
            let mask = route.prefixLength == 32 ? UInt32.max : ~(UInt32.max >> UInt32(route.prefixLength))
            let network = route.destination & mask
            guard !ignored(network), !(route.prefixLength == 32 && local.contains(network)) else { continue }
            prohibited.insert("\(format(network))/\(route.prefixLength)")
            if vpnInterfacePrefixes.contains(where: route.interface.hasPrefix) { vpn.insert(route.interface) }
        }
        return HostRouteClassification(
            prohibitedPrefixes: prohibited.sorted(), protectedPrefixes: protectedPrefixes,
            hostPrefixes: hosts.sorted(), vpnInterfaces: vpn.sorted())
    }

    /// Loopback, link-local, multicast and limited broadcast are never
    /// reachable through a session regardless of routes.
    static func ignored(_ address: UInt32) -> Bool {
        address >> 24 == 127 || address >> 16 == 0xA9FE || address >> 28 == 0xE || address == UInt32.max
            || address == 0
    }

    public static func format(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xff) }.joined(separator: ".")
    }
}

public enum HostRouteEvent: Equatable, Sendable {
    /// The environment is unknown: suspend before any new host dial.
    case uncertain(String)
    /// A complete snapshot at a newer revision.
    case snapshot(NetworkRouteSnapshot)
}
