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

// MARK: C38 (#217): a missed wake signal

// Platform-neutral: the monitor is driven through `handle(_:)`, with a fixed
// scan, so neither IOKit nor logind is involved. Linux runs these too.

private actor WakeEvents {
    var all: [HostRouteEvent] = []
    func append(_ event: HostRouteEvent) { all.append(event) }
}

private final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// Polls until `condition` holds or `limit` passes.
private func eventually(_ limit: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + limit
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// A monitor that feeds a session table with one active session (`run-a`),
/// as the manager wires them.
private func wakeRig(
    fallback: Duration, slowDelivery: Duration = .seconds(30),
    awakeSleep: @escaping @Sendable (Duration) async throws -> Void = HostRouteMonitor.sleepAwake,
    sinkDelay: @escaping @Sendable (HostRouteEvent) -> Duration = { _ in .zero },
    sinkWait: @escaping @Sendable (HostRouteEvent, LogLines) async -> Void = { _, _ in }
) async throws -> (HostRouteMonitor, NetworkSessionTable, FakeProvider, WakeEvents, LogLines) {
    let initial = HostRouteClassifier.classify(interfaces: [], routes: [])
    let provider = FakeProvider()
    let table = NetworkSessionTable(provider: provider, routes: HostRouteRevisions(initial: initial).current)
    _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1, network: network())
    let events = WakeEvents(), lines = LogLines()
    let monitor = HostRouteMonitor(
        initial: initial, window: .milliseconds(10), wakeFallback: fallback, slowDelivery: slowDelivery,
        scan: { initial }, awakeSleep: awakeSleep, log: { lines.append($0) }
    ) { event in
        let delay = sinkDelay(event)
        if delay > .zero { try? await Task.sleep(for: delay) }
        await sinkWait(event, lines)
        await events.append(event)
        await table.routeEvent(event)
    }
    return (monitor, table, provider, events, lines)
}

/// Awake time the test controls. It moves only when the test advances it, as
/// a `SuspendingClock` moves only while the host is awake.
private final class AwakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Duration = .zero
    func advance(_ by: Duration) { lock.withLock { now += by } }
    var elapsed: Duration { lock.withLock { now } }
    func sleep(_ duration: Duration) async throws {
        let end = elapsed + duration
        while elapsed < end { try await Task.sleep(for: .milliseconds(5)) }  // throws when cancelled
    }
}

private func isSnapshot(_ event: HostRouteEvent) -> Bool {
    if case .snapshot = event { return true }
    return false
}

@Test func aSleepWithNoWakeSignalResumesSessionsAfterTheFallback() async throws {
    let (monitor, table, provider, events, lines) = try await wakeRig(fallback: .milliseconds(200))
    await monitor.handle(.sleeping)
    await table.settle()
    #expect(await table.state(runID: "run-a")?.phase == .suspended)
    // No `.woke` ever arrives: the fallback rescans on its own.
    #expect(await eventually { await events.all.contains(where: isSnapshot) })
    await table.settle()
    #expect(lines.all == ["host routes: no wake signal after 0.2 s awake; rescanning"])
    let all = await events.all
    #expect(all.first == .uncertain("system sleep") && all.count == 2)
    if case .snapshot(let snapshot)? = all.last { #expect(snapshot.routeRevision == 2) }
    #expect(await provider.calls(for: "run-a") == [.open("run-a"), .activate("run-a"), .suspend("run-a"), .resume("run-a", 2)])
    let state = await table.state(runID: "run-a")
    #expect(state?.phase == .active && state?.revision == 2)
}

@Test func timeAsleepDoesNotCountTowardTheFallback() async throws {
    let awake = AwakeTime()
    let (monitor, table, provider, events, lines) = try await wakeRig(
        fallback: .seconds(60), awakeSleep: { try await awake.sleep($0) })
    await monitor.handle(.sleeping)
    await table.settle()
    // Asleep: wall time passes and awake time doesn't; then 59 s awake.
    try await Task.sleep(for: .milliseconds(300))
    awake.advance(.seconds(59))
    try await Task.sleep(for: .milliseconds(100))
    #expect(lines.all.isEmpty, "not yet: \(lines.all)")
    #expect(await events.all == [.uncertain("system sleep")])
    #expect(await table.state(runID: "run-a")?.phase == .suspended)
    awake.advance(.seconds(1))  // the 60th awake second
    #expect(await eventually { await events.all.contains(where: isSnapshot) })
    await table.settle()
    #expect(lines.all == ["host routes: no wake signal after 60 s awake; rescanning"])
    #expect(await provider.calls(for: "run-a").last == .resume("run-a", 2))
    #expect(await table.state(runID: "run-a")?.phase == .active)
}

@Test func aTimelyWakeCancelsTheFallback() async throws {
    let (monitor, table, provider, events, lines) = try await wakeRig(fallback: .milliseconds(200))
    await monitor.handle(.sleeping)
    try await Task.sleep(for: .milliseconds(20))
    await monitor.handle(.woke)
    #expect(await eventually { await events.all.contains(where: isSnapshot) })
    try await Task.sleep(for: .milliseconds(400))  // past the fallback
    await table.settle()
    #expect(lines.all.isEmpty, "the fallback never fires: \(lines.all)")
    let all = await events.all
    #expect(all.count == 3)
    #expect(Array(all.prefix(2)) == [.uncertain("system sleep"), .uncertain("system wake")])
    #expect(await provider.calls(for: "run-a").last == .resume("run-a", 2))
    #expect(await table.state(runID: "run-a")?.phase == .active)
}

@Test func aLateWakeAfterTheFallbackIsStillAWake() async throws {
    // The fallback can fire in an hours-long dark wake; the full wake can
    // follow more sleep. So a late wake re-proves the routes, as any wake does.
    let (monitor, table, provider, events, lines) = try await wakeRig(fallback: .milliseconds(100))
    await monitor.handle(.sleeping)
    #expect(await eventually { await events.all.contains(where: isSnapshot) })
    await table.settle()
    #expect(await table.state(runID: "run-a")?.revision == 2)
    await monitor.handle(.woke)
    #expect(await eventually { await events.all.filter(isSnapshot).count == 2 })
    try await Task.sleep(for: .milliseconds(200))  // past the old fallback time
    await table.settle()
    let all = await events.all
    #expect(all.count == 4)
    #expect(all[0] == .uncertain("system sleep") && all[2] == .uncertain("system wake"))
    if case .snapshot(let snapshot) = all[3] { #expect(snapshot.routeRevision == 3) }
    #expect(lines.all.count == 1, "the fallback fired once: \(lines.all)")
    #expect(await provider.calls(for: "run-a") == [
        .open("run-a"), .activate("run-a"), .suspend("run-a"), .resume("run-a", 2),
        .suspend("run-a"), .resume("run-a", 3),
    ])
    let state = await table.state(runID: "run-a")
    #expect(state?.phase == .active && state?.revision == 3)
}

@Test func anEarlierSleepsFallbackCannotEndALaterSleep() async throws {
    let (monitor, table, _, events, lines) = try await wakeRig(fallback: .seconds(60))
    await monitor.handle(.sleeping)  // generation 1
    await monitor.handle(.woke)
    #expect(await eventually { await events.all.contains(where: isSnapshot) })
    await monitor.handle(.sleeping)  // generation 2
    await table.settle()
    let before = await events.all
    await monitor.wakeFallbackFired(1)  // generation 1's timer, late
    try await Task.sleep(for: .milliseconds(100))
    #expect(await events.all == before)
    #expect(lines.all.isEmpty)
    #expect(await table.state(runID: "run-a")?.phase == .suspended, "still asleep")
}

@Test func aSlowRouteEventDeliveryIsLoggedOnce() async throws {
    // C55 (#474): the delivery lasts until the warning is logged (at most
    // 10 s), not a fixed 400 ms, so a loaded host that starts the watch late
    // still sees a slow delivery.
    let (monitor, _, _, events, lines) = try await wakeRig(
        fallback: .seconds(60), slowDelivery: .milliseconds(100),
        sinkDelay: { $0 == .uncertain("system sleep") ? .milliseconds(400) : .zero },
        sinkWait: { event, lines in
            guard event == .uncertain("system sleep") else { return }
            let deadline = ContinuousClock.now + .seconds(10)
            while lines.all.isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        })
    await monitor.handle(.sleeping)  // returns once the slow delivery is done
    #expect(await events.all == [.uncertain("system sleep")])
    #expect(lines.all == ["host routes: a route event is still being applied after 0.1 s"])
}
