import Foundation
import KoalaConfiguration
import KoalaSystem
import Testing
@testable import KoalaNetwork

// S01C1: host route parsing and classification, revision semantics, the
// monitor's uncertainty ordering, and the session table's fail-closed fan-out.

// L01B4: the parser, classifier and monitor read Darwin's route table and
// route socket; the Linux observer and classifier are L06.
#if canImport(Darwin)
// MARK: Route table parsing

private func address(_ text: String) -> UInt32 {
    var value = in_addr()
    inet_pton(AF_INET, text, &value)
    return UInt32(bigEndian: value.s_addr)
}

/// One `rt_msghdr` message with DST, GATEWAY and NETMASK sockaddrs.
private func routeMessage(
    destination: String, maskLength: Int?, flags: Int32, index: UInt16 = 7,
    truncatedMask: Bool = false, version: UInt8 = UInt8(RTM_VERSION)
) -> Data {
    func sockaddrIn(_ value: UInt32, length: Int = 16) -> [UInt8] {
        var bytes = [UInt8(length), UInt8(AF_INET), 0, 0]
        bytes += [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
        bytes += [UInt8](repeating: 0, count: 8)
        return Array(bytes.prefix(length)) + [UInt8](repeating: 0, count: ((length + 3) & ~3) - length)
    }
    var addrs = RTA_DST | RTA_GATEWAY
    var body = sockaddrIn(address(destination)) + sockaddrIn(address("10.0.0.1"))
    if let maskLength {
        addrs |= RTA_NETMASK
        let mask = maskLength == 0 ? 0 : ~(UInt32.max >> UInt32(maskLength))
        // The kernel trims trailing zero bytes from netmasks.
        let significant = truncatedMask ? 4 + (maskLength + 7) / 8 : 8
        body += sockaddrIn(mask, length: significant)
    }
    var header = rt_msghdr()
    header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
    header.rtm_version = version
    header.rtm_type = UInt8(RTM_GET)
    header.rtm_index = index
    header.rtm_flags = flags
    header.rtm_addrs = addrs
    return withUnsafeBytes(of: &header) { Data($0) } + Data(body)
}

@Test func routeTableParsingReadsDestinationsMasksAndFlags() throws {
    let dump = routeMessage(destination: "10.8.0.0", maskLength: 16, flags: RTF_UP | RTF_STATIC, truncatedMask: true)
        + routeMessage(destination: "0.0.0.0", maskLength: 0, flags: RTF_UP | RTF_GATEWAY)
        + routeMessage(destination: "10.9.9.9", maskLength: nil, flags: RTF_UP | RTF_HOST, index: 9)
    let routes = try HostRouteTableParser.parse(dump) { $0 == 9 ? "utun4" : "en0" }
    #expect(routes == [
        HostRouteEntry(destination: address("10.8.0.0"), prefixLength: 16, flags: RTF_UP | RTF_STATIC, interface: "en0"),
        HostRouteEntry(destination: 0, prefixLength: 0, flags: RTF_UP | RTF_GATEWAY, interface: "en0"),
        HostRouteEntry(destination: address("10.9.9.9"), prefixLength: 32, flags: RTF_UP | RTF_HOST, interface: "utun4"),
    ])
}

@Test func routeTableParsingRejectsTruncationAndForeignVersions() {
    let message = routeMessage(destination: "10.8.0.0", maskLength: 16, flags: RTF_UP)
    #expect(throws: HostRouteTableParser.ParseError.truncated) {
        _ = try HostRouteTableParser.parse(message.prefix(message.count - 3)) { _ in "en0" }
    }
    #expect(throws: HostRouteTableParser.ParseError.self) {
        _ = try HostRouteTableParser.parse(routeMessage(destination: "10.8.0.0", maskLength: 16, flags: RTF_UP,
                                                        version: 9)) { _ in "en0" }
    }
}

@Test func classificationProhibitsConnectedAndRoutedNetworksOnly() {
    let interfaces = [
        HostInterfaceAddress(interface: "en0", address: address("172.16.1.167"), mask: address("255.255.252.0")),
        HostInterfaceAddress(interface: "lo0", address: address("127.0.0.1"), mask: address("255.0.0.0")),
    ]
    let routes = [
        HostRouteEntry(destination: 0, prefixLength: 0, flags: RTF_UP | RTF_GATEWAY, interface: "en0"),
        HostRouteEntry(destination: address("10.8.0.0"), prefixLength: 16, flags: RTF_UP | RTF_STATIC, interface: "utun4"),
        HostRouteEntry(destination: address("10.9.9.9"), prefixLength: 32, flags: RTF_UP | RTF_HOST, interface: "utun4"),
        // Neighbor cache, broadcast, multicast, loopback, link-local, down.
        HostRouteEntry(destination: address("172.16.0.1"), prefixLength: 32,
                       flags: RTF_UP | RTF_HOST | RTF_LLINFO | RTF_WASCLONED, interface: "en0"),
        HostRouteEntry(destination: address("172.16.3.255"), prefixLength: 32, flags: RTF_UP | RTF_BROADCAST, interface: "en0"),
        HostRouteEntry(destination: address("224.0.0.0"), prefixLength: 4, flags: RTF_UP, interface: "en0"),
        HostRouteEntry(destination: address("127.0.0.0"), prefixLength: 8, flags: RTF_UP, interface: "lo0"),
        HostRouteEntry(destination: address("169.254.0.0"), prefixLength: 16, flags: RTF_UP, interface: "en0"),
        HostRouteEntry(destination: address("10.20.0.0"), prefixLength: 16, flags: RTF_STATIC, interface: "en0"),
        // The host's own address as a host route is a host prefix, not a route.
        HostRouteEntry(destination: address("172.16.1.167"), prefixLength: 32, flags: RTF_UP | RTF_HOST, interface: "lo0"),
    ]
    let value = HostRouteClassifier.classify(interfaces: interfaces, routes: routes)
    #expect(value.prohibitedPrefixes == ["10.8.0.0/16", "10.9.9.9/32", "172.16.0.0/22"])
    #expect(value.hostPrefixes == ["172.16.1.167/32"])
    #expect(value.protectedPrefixes == ["192.168.127.0/24"])
    #expect(value.vpnInterfaces == ["utun4"])
}

@Test func revisionsAdvanceOnChangeAndAlwaysAfterUncertainty() {
    let first = HostRouteClassifier.classify(interfaces: [], routes: [])
    let changed = HostRouteClassifier.classify(interfaces: [], routes: [
        HostRouteEntry(destination: address("10.8.0.0"), prefixLength: 16, flags: RTF_UP, interface: "utun4")])
    var revisions = HostRouteRevisions(initial: first)
    #expect(revisions.current.routeRevision == 1)
    #expect(revisions.next(first, afterUncertainty: false) == nil, "an unchanged scan is not a revision")
    #expect(revisions.next(changed, afterUncertainty: false)?.routeRevision == 2)
    #expect(revisions.next(changed, afterUncertainty: true)?.routeRevision == 3,
            "suspended sessions need a strictly newer revision even when nothing changed")
}

@Test func liveHostScanIsCompleteAndConsistent() throws {
    let value = try HostRouteScanner.classify()
    let interfaces = HostRouteScanner.interfaces().filter { !HostRouteClassifier.ignored($0.address) }
    #expect(value.hostPrefixes.count == Set(interfaces.map(\.address)).count)
    #expect(value.prohibitedPrefixes.allSatisfy { !$0.hasPrefix("127.") && $0 != "0.0.0.0/0" })
}

// MARK: Monitor ordering

private actor EventLog {
    var events: [HostRouteEvent] = []
    func append(_ event: HostRouteEvent) { events.append(event) }
}

@Test func monitorReportsUncertaintyBeforeTheNextCompleteSnapshot() async {
    let log = EventLog()
    let initial = HostRouteClassifier.classify(interfaces: [], routes: [])
    let monitor = HostRouteMonitor(initial: initial) { await log.append($0) }
    await monitor.apply(initial)
    #expect(await log.events.isEmpty, "an unchanged scan reports nothing")
    await monitor.handle(.sleeping)
    await monitor.rescan()  // skipped while asleep
    await monitor.apply(initial)
    let events = await log.events
    #expect(events.first == .uncertain("system sleep"))
    #expect(events.count == 2)
    if case .snapshot(let snapshot)? = events.last { #expect(snapshot.routeRevision == 2) }
    else { Issue.record("no snapshot after uncertainty: \(events)") }
}
#endif

// MARK: Session table fan-out

private actor FakeProvider: NetworkSessionProvider {
    enum Call: Equatable { case open(String), activate(String), suspend(String), resume(String, UInt64), close(String) }
    private(set) var calls: [Call] = []
    private var runs: [NetworkSessionHandle: String] = [:]
    private var phases: [String: NetworkSessionPhase] = [:]
    private var revisions: [String: UInt64] = [:]
    var failResume: Set<String> = []
    var resumeDelay: Duration = .zero

    func setFailResume(_ run: String) { failResume.insert(run) }
    func setResumeDelay(_ delay: Duration) { resumeDelay = delay }

    private func observation(_ handle: NetworkSessionHandle) -> NetworkSessionObservation {
        let run = runs[handle] ?? "?"
        return NetworkSessionObservation(
            handle: handle, runId: run, helperPID: 1, phase: phases[run] ?? .failed, helperAlive: phases[run] != .failed,
            lastSequence: 1, routeRevision: revisions[run] ?? 0, activeFlows: 0, openedFlows: 0,
            closedFlows: 0, denialEvents: 0, failure: nil, published: [])
    }

    func openSession(_ activation: NetworkActivation) async throws -> NetworkSessionOpenResult {
        let handle = NetworkSessionHandle(rawValue: "h-\(activation.runId)")
        runs[handle] = activation.runId; phases[activation.runId] = .opened
        revisions[activation.runId] = activation.routeRevision
        calls.append(.open(activation.runId))
        var pair: [Int32] = [0, 0]
        _ = pair.withUnsafeMutableBufferPointer { socketpair(AF_UNIX, LibC.datagramSocket, 0, $0.baseAddress) }
        close(pair[1])
        return NetworkSessionOpenResult(handle: handle, packetEndpoint: NetworkPacketEndpoint(descriptor: pair[0]),
                                        helperPID: 1)
    }
    func activate(_ handle: NetworkSessionHandle) async throws -> NetworkSessionObservation {
        calls.append(.activate(runs[handle]!)); phases[runs[handle]!] = .active; return observation(handle)
    }
    func observe(_ handle: NetworkSessionHandle) async throws -> NetworkSessionObservation { observation(handle) }
    func suspendEgress(_ handle: NetworkSessionHandle, reason: String) async throws -> NetworkSessionObservation {
        let run = runs[handle]!
        guard phases[run] == .active else { throw NetworkProviderError.invalidPhase("\(phases[run]!)") }
        calls.append(.suspend(run)); phases[run] = .suspended; return observation(handle)
    }
    func resumeEgress(
        _ handle: NetworkSessionHandle, routeRevision: UInt64, prohibitedPrefixes: [String],
        protectedPrefixes: [String], hostPrefixes: [String], policyDigest: String
    ) async throws -> NetworkSessionObservation {
        let run = runs[handle]!
        if resumeDelay > .zero { try await Task.sleep(for: resumeDelay) }
        guard phases[run] == .suspended, routeRevision > revisions[run]! else {
            throw NetworkProviderError.invalidActivation("resume out of order")
        }
        calls.append(.resume(run, routeRevision))
        if failResume.contains(run) { phases[run] = .failed; throw NetworkProviderError.helperFailed("lifecycle EOF") }
        phases[run] = .active; revisions[run] = routeRevision; return observation(handle)
    }
    func closeSession(_ handle: NetworkSessionHandle) async throws {
        if let run = runs[handle] { calls.append(.close(run)); phases[run] = .failed }
    }
    func calls(for run: String) -> [Call] {
        calls.filter {
            switch $0 {
            case .open(let r), .activate(let r), .suspend(let r), .close(let r), .resume(let r, _): return r == run
            }
        }
    }
}

private func network(_ allow: String = "[]") throws -> VMNetwork {
    try ConfigurationParser.validateVMSpec(Data("""
    {"name":"box","mode":"environment","image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
     "network":{"internet":true,"allow":\(allow),"publish":[]}}
    """.utf8)).spec.network
}

private func snapshot(_ revision: UInt64, prohibited: [String] = [], protected: [String] = ["192.168.127.0/24"])
    -> NetworkRouteSnapshot {
    NetworkRouteSnapshot(routeRevision: revision, prohibitedPrefixes: prohibited, protectedPrefixes: protected,
                         hostPrefixes: [])
}

@Test func aRouteChangeSuspendsThenResumesEverySessionInOrder() async throws {
    let provider = FakeProvider()
    let table = NetworkSessionTable(provider: provider, routes: snapshot(1))
    _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1, network: network())
    _ = try await table.open(vmID: "vm-b", runID: "run-b", specGeneration: 1, network: network())
    await table.routeEvent(.snapshot(snapshot(2, prohibited: ["10.8.0.0/16"])))
    await table.settle()
    for run in ["run-a", "run-b"] {
        #expect(await provider.calls(for: run) == [.open(run), .activate(run), .suspend(run), .resume(run, 2)])
        let state = await table.state(runID: run)
        #expect(state?.phase == .active && state?.revision == 2)
    }
    // A stale snapshot is ignored.
    await table.routeEvent(.snapshot(snapshot(2)))
    await table.settle()
    #expect(await provider.calls(for: "run-a").count == 4)
}

@Test func uncertaintyWithoutASnapshotKeepsEverySessionSuspended() async throws {
    let provider = FakeProvider()
    let table = NetworkSessionTable(provider: provider, routes: snapshot(1))
    _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1, network: network())
    await table.routeEvent(.uncertain("route notification overflow"))
    await table.settle()
    #expect(await table.state(runID: "run-a")?.phase == .suspended)
    // A session opened while uncertain is suspended before it is returned.
    _ = try await table.open(vmID: "vm-b", runID: "run-b", specGeneration: 1, network: network())
    #expect(await table.state(runID: "run-b")?.phase == .suspended)
    #expect(await provider.calls.contains { if case .resume = $0 { return true }; return false } == false)
    await table.routeEvent(.snapshot(snapshot(2)))
    await table.settle()
    let (a, b) = (await table.state(runID: "run-a"), await table.state(runID: "run-b"))
    #expect(a?.phase == .active && b?.phase == .active)
}

@Test func aFailedTransitionFailsOnlyItsSession() async throws {
    let provider = FakeProvider()
    await provider.setFailResume("run-a")
    let table = NetworkSessionTable(provider: provider, routes: snapshot(1))
    _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1, network: network())
    _ = try await table.open(vmID: "vm-b", runID: "run-b", specGeneration: 1, network: network())
    await table.routeEvent(.snapshot(snapshot(2)))
    await table.settle()
    #expect(await table.failedRuns() == ["run-a"], "the failed session is reported for Degraded")
    #expect(await table.hasSession(runID: "run-a") == false)
    let b = await table.state(runID: "run-b")
    #expect(b?.phase == .active && b?.revision == 2)
}

@Test func aSnapshotThePolicyCannotCompileAgainstFailsTheSession() async throws {
    let provider = FakeProvider()
    let table = NetworkSessionTable(provider: provider, routes: snapshot(1))
    let lan = try network(#"[{"kind":"lan","cidr":"192.168.50.0/24","protocol":"tcp","ports":[22]}]"#)
    _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1, network: lan)
    _ = try await table.open(vmID: "vm-b", runID: "run-b", specGeneration: 1, network: network())
    // The new environment protects the granted LAN (e.g. a new Koala pool).
    await table.routeEvent(.snapshot(snapshot(2, protected: ["192.168.127.0/24", "192.168.50.0/24"])))
    await table.settle()
    #expect(await table.failedRuns() == ["run-a"])
    #expect(await provider.calls(for: "run-a").last == .suspend("run-a"), "it stays suspended: no stale resume")
    #expect(await table.state(runID: "run-b")?.revision == 2)
}

@Test func snapshotsArrivingMidTransitionCoalesceToTheNewest() async throws {
    let provider = FakeProvider()
    await provider.setResumeDelay(.milliseconds(50))
    let table = NetworkSessionTable(provider: provider, routes: snapshot(1))
    _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1, network: network())
    await table.routeEvent(.snapshot(snapshot(2)))
    await table.routeEvent(.snapshot(snapshot(3)))
    await table.routeEvent(.snapshot(snapshot(4)))
    await table.settle()
    let resumes = await provider.calls(for: "run-a").compactMap { call -> UInt64? in
        if case .resume(_, let revision) = call { return revision }; return nil
    }
    #expect(resumes.last == 4 && resumes == resumes.sorted() && resumes.count <= 2,
            "only the newest snapshot (plus one in flight) is applied: \(resumes)")
    #expect(await table.state(runID: "run-a")?.revision == 4)
}
