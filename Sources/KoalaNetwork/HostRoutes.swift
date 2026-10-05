import Darwin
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

public enum HostRouteClassifier {
    /// The Koala guest/gateway pool.
    public static let protectedPrefixes = ["192.168.127.0/24"]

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
            guard route.flags & RTF_UP != 0,
                  route.flags & (RTF_WASCLONED | RTF_LLINFO | RTF_BROADCAST | RTF_MULTICAST) == 0,
                  (1...32).contains(route.prefixLength) else { continue }
            let mask = route.prefixLength == 32 ? UInt32.max : ~(UInt32.max >> UInt32(route.prefixLength))
            let network = route.destination & mask
            guard !ignored(network), !(route.prefixLength == 32 && local.contains(network)) else { continue }
            prohibited.insert("\(format(network))/\(route.prefixLength)")
            if ["utun", "ipsec", "ppp"].contains(where: route.interface.hasPrefix) { vpn.insert(route.interface) }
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

/// Parses `sysctl` `NET_RT_DUMP` output: a sequence of `rt_msghdr` messages,
/// each followed by the sockaddrs named in `rtm_addrs` (4-byte aligned).
public enum HostRouteTableParser {
    public enum ParseError: Error, Equatable { case truncated, malformed(String) }

    public static func parse(_ data: Data, interfaceName: (Int) -> String) throws -> [HostRouteEntry] {
        let header = MemoryLayout<rt_msghdr>.size
        var routes: [HostRouteEntry] = []
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                guard raw.count - offset >= 4 else { throw ParseError.truncated }
                let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= header, offset + length <= raw.count else { throw ParseError.truncated }
                let message = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + length)])
                offset += length
                let version = message[2], type = message[3]
                guard version == UInt8(RTM_VERSION) else { throw ParseError.malformed("version \(version)") }
                guard type == UInt8(RTM_GET) || type == UInt8(RTM_ADD) else { continue }
                let index = Int(message.loadUnaligned(
                    fromByteOffset: MemoryLayout<rt_msghdr>.offset(of: \.rtm_index)!, as: UInt16.self))
                let flags = message.loadUnaligned(
                    fromByteOffset: MemoryLayout<rt_msghdr>.offset(of: \.rtm_flags)!, as: Int32.self)
                let addresses = message.loadUnaligned(
                    fromByteOffset: MemoryLayout<rt_msghdr>.offset(of: \.rtm_addrs)!, as: Int32.self)
                var cursor = header
                var destination: (family: UInt8, address: UInt32)?
                var mask: UInt32?
                for slot in 0..<Int(RTAX_MAX) where addresses & (1 << slot) != 0 {
                    guard cursor < message.count else { throw ParseError.truncated }
                    let saLength = Int(message[cursor])
                    let span = saLength == 0 ? 4 : ((saLength + 3) & ~3)
                    guard cursor + max(saLength, 1) <= message.count else { throw ParseError.truncated }
                    let family = saLength >= 2 ? message[cursor + 1] : 0
                    // sin_addr starts at byte 4; a netmask may be truncated.
                    var value: UInt32 = 0
                    for byte in 0..<4 where 4 + byte < saLength {
                        value |= UInt32(message[cursor + 4 + byte]) << UInt32(24 - 8 * byte)
                    }
                    if slot == Int(RTAX_DST) { destination = (family, value) }
                    if slot == Int(RTAX_NETMASK) { mask = value }
                    cursor += span
                }
                guard let destination, destination.family == UInt8(AF_INET) else { continue }
                let prefix: Int
                if flags & RTF_HOST != 0 { prefix = 32 }
                else if let mask {
                    guard (~mask).leadingZeroBitCount + mask.trailingZeroBitCount == 32 else {
                        throw ParseError.malformed("non-contiguous netmask")
                    }
                    prefix = mask.nonzeroBitCount
                } else { prefix = 0 }
                routes.append(HostRouteEntry(destination: destination.address, prefixLength: prefix,
                                             flags: flags, interface: interfaceName(index)))
            }
        }
        return routes
    }
}

/// Reads the live host environment (unprivileged).
public enum HostRouteScanner {
    public static func interfaces() -> [HostInterfaceAddress] {
        var result: [HostInterfaceAddress] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let mask = entry.pointee.ifa_netmask else { continue }
            let host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            result.append(HostInterfaceAddress(
                interface: String(cString: entry.pointee.ifa_name), address: host, mask: bits))
        }
        return result
    }

    public static func routeTable() throws -> Data {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        for _ in 0..<4 {  // the table can grow between the size and the read
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else {
                throw NetworkProviderError.system("route table size", errno)
            }
            size += size / 4 + 4096
            var data = Data(count: size)
            let result = data.withUnsafeMutableBytes { sysctl(&mib, UInt32(mib.count), $0.baseAddress, &size, nil, 0) }
            if result == 0 { return data.prefix(size) }
            guard errno == ENOMEM else { throw NetworkProviderError.system("route table", errno) }
        }
        throw NetworkProviderError.system("route table kept growing", ENOMEM)
    }

    public static func interfaceName(_ index: Int) -> String {
        var buffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        guard index > 0, if_indextoname(UInt32(index), &buffer) != nil else { return "if\(index)" }
        return String(cString: buffer)
    }

    /// A complete scan, or an error (never a partial snapshot).
    public static func classify() throws -> HostRouteClassification {
        let routes = try HostRouteTableParser.parse(try routeTable(), interfaceName: interfaceName)
        return HostRouteClassifier.classify(interfaces: interfaces(), routes: routes)
    }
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
