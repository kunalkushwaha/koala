// L06E: the host route view on Linux: rtnetlink's routes classified, a real
// scan, a real route change seen by the monitor (needs NET_ADMIN:
// KOALA_ROUTE_TEST=1), and logind's sleep signal on a private bus
// (KOALA_TEST_BUS=1, which scripts/check-linux.sh sets in its D-Bus phase).
#if os(Linux)
import CKoalaSystem
import CKoalaTestSupport
import Foundation
import KoalaSystem
import Testing
@testable import KoalaNetwork

private func address(_ text: String) -> UInt32 {
    text.split(separator: ".").reduce(UInt32(0)) { $0 << 8 | UInt32($1)! }
}

private func route(_ destination: String, _ length: UInt8, type: UInt8 = 1, table: UInt32 = 254, interface: Int32 = 2) -> koala_route {
    koala_route(destination: address(destination), prefix_length: length, type: type, table: table,
                output_interface: interface)
}

@Test func linuxRoutesCountOnlyUnicastOutsideTheLocalTable() {
    let names: (Int) -> String = { [2: "eth0", 3: "wg0", 4: "tun0"][$0] ?? "if\($0)" }
    let entries = HostRouteScanner.entries([
        route("0.0.0.0", 0),                                 // default: never a prefix
        route("192.168.1.0", 24),                            // the LAN
        route("10.8.0.0", 24, table: 51820, interface: 3),   // WireGuard's own table
        route("10.9.0.0", 16, interface: 4),                 // a tun VPN
        route("192.168.1.10", 32, type: 2, table: 255),      // local: the host's own address
        route("192.168.1.255", 32, type: 3, table: 255),     // broadcast
        route("172.30.0.0", 16, type: 6),                    // prohibit (RTN_PROHIBIT)
        route("169.254.0.0", 16),                            // link-local: ignored
        route("224.0.0.0", 4),                               // multicast: ignored
    ], interfaceName: names)
    #expect(entries.filter { $0.flags != 0 }.count == 6)
    let classified = HostRouteClassifier.classify(
        interfaces: [HostInterfaceAddress(interface: "eth0", address: address("192.168.1.10"), mask: address("255.255.255.0")),
                     HostInterfaceAddress(interface: "lo", address: address("127.0.0.1"), mask: address("255.0.0.0"))],
        routes: entries)
    #expect(classified.prohibitedPrefixes == ["10.8.0.0/24", "10.9.0.0/16", "192.168.1.0/24"])
    #expect(classified.hostPrefixes == ["192.168.1.10/32"])
    #expect(classified.vpnInterfaces == ["tun0", "wg0"])
    #expect(classified.protectedPrefixes == HostRouteClassification.protectedPool)
}

@Test func theRealHostIsScanned() throws {
    let routes = try HostRouteScanner.kernelRoutes()
    #expect(!routes.isEmpty)
    let classified = try HostRouteScanner.classify()
    let own = HostRouteScanner.interfaces().filter { $0.address >> 24 != 127 }
    #expect(!own.isEmpty, "a non-loopback address")
    for item in own {
        #expect(classified.hostPrefixes.contains("\(HostRouteClassifier.format(item.address))/32"), "\(classified)")
    }
    #expect(!classified.prohibitedPrefixes.contains { $0.hasPrefix("127.") || $0.hasPrefix("0.0.0.0") })
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [HostRouteEvent] = []
    func add(_ event: HostRouteEvent) { lock.withLock { values.append(event) } }
    var all: [HostRouteEvent] { lock.withLock { values } }
    func wait(until condition: ([HostRouteEvent]) -> Bool, seconds: Double = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition(all) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition(all)
    }
}

private func ip(_ arguments: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/ip")
    process.arguments = arguments.split(separator: " ").map(String.init)
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0, "ip \(arguments)")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KOALA_ROUTE_TEST"] == "1", "needs NET_ADMIN (KOALA_ROUTE_TEST=1)"))
func theMonitorSeesARealRouteChange() async throws {
    let events = Events()
    let monitor = HostRouteMonitor(initial: try HostRouteScanner.classify(), window: .milliseconds(50)) { events.add($0) }
    try await monitor.start()
    defer { Task { await monitor.stop() } }
    func prohibits(_ prefix: String) -> ([HostRouteEvent]) -> Bool {
        { $0.contains { if case .snapshot(let s) = $0 { return s.prohibitedPrefixes.contains(prefix) } else { return false } } }
    }
    try ip("link add koala-l06e type dummy")
    try ip("addr add 10.99.7.1/24 dev koala-l06e")
    try ip("link set koala-l06e up")
    #expect(events.wait(until: prohibits("10.99.7.0/24")), "\(events.all)")
    let before = events.all.count
    try ip("link del koala-l06e")
    #expect(events.wait(until: { all in
        all.count > before && { if case .snapshot(let s) = all.last! { return !s.prohibitedPrefixes.contains("10.99.7.0/24") } else { return false } }()
    }), "\(events.all)")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["KOALA_TEST_BUS"] == "1", "needs a private D-Bus (KOALA_TEST_BUS=1)"))
func logindSleepAndWakeMakeTheViewUncertainAndRescan() async throws {
    // The private session bus stands in for the system bus.
    setenv("DBUS_SYSTEM_BUS_ADDRESS", ProcessInfo.processInfo.environment["DBUS_SESSION_BUS_ADDRESS"] ?? "", 1)
    let events = Events()
    let logged = Events()
    let monitor = HostRouteMonitor(initial: try HostRouteScanner.classify(), window: .milliseconds(50)) { events.add($0) }
    try await monitor.start(log: { logged.add(.uncertain($0)) })
    defer { Task { await monitor.stop() } }
    #expect(logged.all.isEmpty, "\(logged.all)")
    try await Task.sleep(for: .milliseconds(300))  // the match is in place

    // A spoof: the same signal from a peer that is not logind.
    #expect(koala_test_emit_prepare_for_sleep(1, 0) == 0)
    #expect(!events.wait(until: { $0.contains(.uncertain("system sleep")) }, seconds: 1), "a spoof was heard")

    #expect(koala_test_emit_prepare_for_sleep(1, 1) == 0)
    #expect(events.wait(until: { $0.contains(.uncertain("system sleep")) }), "\(events.all)")
    #expect(koala_test_emit_prepare_for_sleep(0, 1) == 0)
    #expect(events.wait(until: { all in
        guard let wake = all.firstIndex(of: .uncertain("system wake")) else { return false }
        return all[wake...].contains { if case .snapshot = $0 { return true } else { return false } }
    }), "\(events.all)")
}

@Test func withoutASystemBusTheMonitorSaysSo() async throws {
    guard ProcessInfo.processInfo.environment["KOALA_TEST_BUS"] != "1" else { return }
    setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/nonexistent/koala-l06e-bus", 1)
    defer { unsetenv("DBUS_SYSTEM_BUS_ADDRESS") }
    let logged = Events()
    let monitor = HostRouteMonitor(initial: .unobserved) { _ in }
    try await monitor.start(log: { logged.add(.uncertain($0)) })
    await monitor.stop()
    #expect(logged.all.count == 1)
    guard case .uncertain(let text)? = logged.all.first else { return }
    #expect(text.hasPrefix("no sleep or wake events: no system bus"), "\(text)")
}
#endif
