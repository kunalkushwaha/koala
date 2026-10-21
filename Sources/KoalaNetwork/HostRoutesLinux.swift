#if os(Linux)
import CKoalaSystem
import Foundation
import KoalaSystem

/// L06E: reads the live host environment on Linux (unprivileged): interface
/// addresses from `getifaddrs`, routes from one rtnetlink dump.
public enum HostRouteScanner {
    static let unicast: UInt8 = 1        // RTN_UNICAST
    static let localTable: UInt32 = 255  // RT_TABLE_LOCAL

    public static func interfaces() -> [HostInterfaceAddress] {
        var result: [HostInterfaceAddress] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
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

    /// Every IPv4 route from the kernel, or an error (never a partial table).
    public static func kernelRoutes() throws -> [koala_route] {
        var capacity = 256
        for _ in 0..<4 {  // the table can grow between two dumps
            var routes = [koala_route](repeating: koala_route(), count: capacity)
            let count = koala_route_dump(&routes, Int32(capacity))
            guard count >= 0 else { throw NetworkProviderError.system("route dump", errno) }
            if Int(count) <= capacity { return Array(routes.prefix(Int(count))) }
            capacity = Int(count) + Int(count) / 4 + 16
        }
        throw NetworkProviderError.system("route table kept growing", ENOMEM)
    }

    /// The kernel's routes as the classifier's entries: unicast routes
    /// outside the `local` table count; the rest are kept but do not.
    public static func entries(_ routes: [koala_route], interfaceName: (Int) -> String) -> [HostRouteEntry] {
        routes.map { route in
            let usable = route.type == unicast && route.table != localTable
            return HostRouteEntry(destination: route.destination, prefixLength: Int(route.prefix_length),
                                  flags: usable ? HostRouteClassifier.linuxUsableRoute : 0,
                                  interface: interfaceName(Int(route.output_interface)))
        }
    }

    public static func interfaceName(_ index: Int) -> String {
        var buffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        guard index > 0, if_indextoname(UInt32(index), &buffer) != nil else { return "if\(index)" }
        return String(cString: buffer)
    }

    /// A complete scan, or an error (never a partial snapshot).
    public static func classify() throws -> HostRouteClassification {
        HostRouteClassifier.classify(interfaces: interfaces(),
                                     routes: entries(try kernelRoutes(), interfaceName: interfaceName))
    }
}
#endif
