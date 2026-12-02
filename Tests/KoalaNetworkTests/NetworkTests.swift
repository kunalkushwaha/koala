import Foundation
import Testing
@_spi(Testing) @testable import KoalaNetwork

private func activation(run: String = "run-1") -> NetworkActivation {
    NetworkActivation(
        vmId: "vm-1", runId: run, specGeneration: 1, routeRevision: 1,
        policyDigest: "sha256:" + String(repeating: "3", count: 64),
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        prohibitedPrefixes: ["0.0.0.0/0"],
        grants: [NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 443)],
        aliases: [], quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2))
}

@Test func activationEncodingMatchesFrozenFieldNames() throws {
    let data = try JSONEncoder().encode(activation())
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["vmId"] as? String == "vm-1")
    #expect(object["runId"] as? String == "run-1")
    let descriptors = try #require(object["descriptors"] as? [String: Int])
    #expect(descriptors == ["packet-socket": 3, "network-lifecycle": 4])
    let grants = try #require(object["grants"] as? [[String: Any]])
    #expect(grants.first?["protocol"] as? String == "tcp")
}

@Test func observationRoundTripsWithoutGuestAuthority() throws {
    let observation = NetworkSessionObservation(
        handle: NetworkSessionHandle(rawValue: "opaque"), runId: "run-1", helperPID: 42,
        phase: .active, helperAlive: true, lastSequence: 3, routeRevision: 2,
        activeFlows: 1, openedFlows: 2, closedFlows: 1, denialEvents: 4, failure: nil,
        published: [NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1",
                                         hostPort: 49152, guestPort: 80)])
    #expect(try JSONDecoder().decode(
        NetworkSessionObservation.self, from: JSONEncoder().encode(observation)) == observation)
}

// S01A1: Swift's encoding has exactly the keys of the frozen v2 fixture,
// which the Go helper decodes with unknown fields disallowed.
@Test func v2ActivationEncodingMatchesTheFrozenFixture() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: repository
        .appendingPathComponent("docs/contracts/fixtures/network/valid/activation.json"))) as? [String: Any])
    let expected = try #require(fixture["instance"] as? [String: Any])
    let value = NetworkActivation(
        vmId: "vm-1", runId: "run-1", specGeneration: 1, routeRevision: 1,
        policyDigest: "sha256:" + String(repeating: "3", count: 64), internet: false,
        guest: NetworkEndpoint(ipv4: "192.0.2.2", mac: "02:00:00:00:00:02"),
        gateway: NetworkEndpoint(ipv4: "192.0.2.1", mac: "02:00:00:00:00:01"),
        prohibitedPrefixes: ["10.0.0.0/8"], protectedPrefixes: ["192.0.2.0/24"],
        hostPrefixes: ["192.168.1.5/32"],
        grants: [NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 443),
                 .lan(protocolName: .udp, cidr: "192.168.1.0/24", port: 5353)],
        aliases: [], quotas: NetworkQuotas(maxFlows: 256, maxPendingDials: 32),
        publish: [NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1",
                                       hostPort: 0, guestPort: 8080)])
    let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    #expect(Set(encoded.keys) == Set(expected.keys))
    // L01B4: compared as canonical JSON. Linux Foundation's NSDictionary
    // equality does not compare nested Swift arrays and dictionaries by value;
    // canonical JSON compares every value, and also tells false from 0.
    func canonical(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
    #expect(try canonical(encoded) == canonical(expected))
}

// S01B1: the provider accepts only a ready report naming exactly the
// requested listeners with actual ports.
@Test func readyReportMustMatchTheRequestedListeners() throws {
    let requested = [
        NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1", hostPort: 0, guestPort: 80),
        NetworkPublishedPort(protocolName: .udp, scope: .lan, hostAddress: "0.0.0.0", hostPort: 5353, guestPort: 53),
    ]
    func report(_ edits: (inout [[String: Any]]) -> Void = { _ in }) -> [[String: Any]] {
        var value: [[String: Any]] = [
            ["protocol": "tcp", "scope": "loopback", "hostAddress": "127.0.0.1", "hostPort": 49152, "guestPort": 80],
            ["protocol": "udp", "scope": "lan", "hostAddress": "0.0.0.0", "hostPort": 5353, "guestPort": 53],
        ]
        edits(&value)
        return value
    }
    let bound = try DedicatedNetworkSessionProvider.boundListeners(report(), requested: requested)
    #expect(bound.map(\.hostPort) == [49152, 5353])
    #expect(try DedicatedNetworkSessionProvider.boundListeners(nil, requested: []).isEmpty)
    #expect(try DedicatedNetworkSessionProvider.boundListeners([Any](), requested: []).isEmpty)
    let bad: [Any?] = [
        nil, [Any](), Array(report().prefix(1)), Array(report().reversed()),
        report { $0[0]["hostPort"] = 0 }, report { $0[0]["hostPort"] = 70000 },
        report { $0[1]["hostPort"] = 5354 }, report { $0[0]["guestPort"] = 81 },
        report { $0[0]["hostAddress"] = "0.0.0.0" }, report { $0[0]["scope"] = "lan" },
        report { $0[0]["extra"] = true }, report { $0[0]["hostPort"] = true },
    ]
    for value in bad {
        #expect(throws: NetworkProviderError.self) {
            _ = try DedicatedNetworkSessionProvider.boundListeners(value, requested: requested)
        }
    }
}

// S01B2B: a helper that cannot start (a publish bind collision) closes with
// its reason, and activation reports that reason instead of a bare EOF.
@Test func activationReportsTheHelpersCloseReason() async throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = root.appendingPathComponent("helper.sh")
    let event = #"{"schemaVersion":1,"runId":"run-1","sequence":1,"kind":"closed","routeRevision":1,"#
        + #""detail":{"reason":"start-failed","error":"listen tcp 127.0.0.1:9: bind: address already in use"}}"#
    try Data("#!/bin/sh\nread line <&4\nprintf '%s\\n' '\(event)' >&4\n".utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)
    // A shell script stands in for koala-net: started unconfined (L04B3).
    let provider = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics"),
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    do {
        _ = try await provider.activate(opened.handle)
        Issue.record("activation succeeded without ready")
    } catch let error as NetworkProviderError {
        #expect(error == .helperFailed(
            "closed before ready: start-failed: listen tcp 127.0.0.1:9: bind: address already in use"))
    }
    try? await provider.closeSession(opened.handle)
}

// S01C3: a route change suspends and resumes a session with live flows. The
// helper closes those flows before acknowledging, and earlier flow events may
// still be queued: the acknowledgement is found after them, and the flow
// counters follow the events.
@Test func suspendAndResumeSkipQueuedFlowEvents() async throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    func event(_ sequence: Int, _ kind: String, revision: Int = 1, detail: String = "") -> String {
        #"{"schemaVersion":1,"runId":"run-1","sequence":\#(sequence),"kind":"\#(kind)","routeRevision":\#(revision)"#
            + (detail.isEmpty ? "}" : #","detail":\#(detail)}"#)
    }
    let script = """
        #!/bin/sh
        read line <&4
        printf '%s\\n' '\(event(1, "ready", detail: #"{"published":[]}"#))' >&4
        printf '%s\\n' '\(event(2, "flow-open", detail: #"{"id":1}"#))' >&4
        read line <&4
        printf '%s\\n' '\(event(3, "flow-close", detail: #"{"id":1}"#))' >&4
        printf '%s\\n' '\(event(4, "suspended"))' >&4
        read line <&4
        printf '%s\\n' '\(event(5, "resumed", revision: 2))' >&4
        read line <&4
        """
    let helper = root.appendingPathComponent("helper.sh")
    try Data(script.utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)
    let provider = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics"), confinement: { _ in },
        confineSpawn: false)
    let opened = try await provider.openSession(activation())
    _ = try await provider.activate(opened.handle)
    let suspended = try await provider.suspendEgress(opened.handle, reason: "route-change")
    #expect(suspended.phase == .suspended)
    #expect(suspended.openedFlows == 1 && suspended.closedFlows == 1 && suspended.activeFlows == 0)
    let resumed = try await provider.resumeEgress(
        opened.handle, routeRevision: 2, prohibitedPrefixes: ["0.0.0.0/0"], protectedPrefixes: [],
        hostPrefixes: [], policyDigest: activation().policyDigest)
    #expect(resumed.phase == .active && resumed.routeRevision == 2)
    try? await provider.closeSession(opened.handle)
}

// C63 (#522): the helper's periodic `counters` report can cross a `suspend`
// or a `resume`. It is applied and skipped like a flow event: the session is
// suspended and resumed, not failed with "expected suspended, got counters".
@Test func suspendAndResumeSkipACountersReportThatCrossesThem() async throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    func event(_ sequence: Int, _ kind: String, revision: Int = 1, detail: String = "") -> String {
        #"{"schemaVersion":1,"runId":"run-1","sequence":\#(sequence),"kind":"\#(kind)","routeRevision":\#(revision)"#
            + (detail.isEmpty ? "}" : #","detail":\#(detail)}"#)
    }
    func counters(_ bytes: Int) -> String {
        #"{"guestSentBytes":\#(bytes),"guestReceivedBytes":\#(bytes),"guestSentPackets":1,"guestReceivedPackets":1}"#
    }
    let script = """
        #!/bin/sh
        read line <&4
        printf '%s\\n' '\(event(1, "ready", detail: #"{"published":[]}"#))' >&4
        read line <&4
        printf '%s\\n' '\(event(2, "counters", detail: counters(100)))' >&4
        printf '%s\\n' '\(event(3, "suspended"))' >&4
        read line <&4
        printf '%s\\n' '\(event(4, "counters", detail: counters(200)))' >&4
        printf '%s\\n' '\(event(5, "resumed", revision: 2))' >&4
        read line <&4
        """
    let helper = root.appendingPathComponent("helper.sh")
    try Data(script.utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)
    let provider = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics"), confinement: { _ in },
        confineSpawn: false)
    let opened = try await provider.openSession(activation())
    _ = try await provider.activate(opened.handle)
    let suspended = try await provider.suspendEgress(opened.handle, reason: "system sleep")
    #expect(suspended.phase == .suspended && suspended.helperAlive)
    #expect(suspended.counters.guestSentBytes == 100)
    let resumed = try await provider.resumeEgress(
        opened.handle, routeRevision: 2, prohibitedPrefixes: ["0.0.0.0/0"], protectedPrefixes: [],
        hostPrefixes: [], policyDigest: activation().policyDigest)
    #expect(resumed.phase == .active && resumed.routeRevision == 2)
    #expect(resumed.counters.guestSentBytes == 200)
    try? await provider.closeSession(opened.handle)
}

// C63 (#522, found on KVM): while `suspendEgress` waits for `suspended`, an
// `observe` must not read the same descriptor (each would get part of a
// line), and a line written in two parts is not lost when a read times out
// between them. The helper writes `suspended` in two halves, 300 ms apart,
// while the test observes throughout. (A regression check: it passes on the
// code before C63 too, whose suspend reader took each byte as it came. The
// one-reader rule's evidence is C63's KVM run; the dropped half is caught
// by `aLineWrittenInTwoPartsIsNotLostBetweenObserves`.)
@Test func observeDuringASuspendNeitherSplitsNorDropsALine() async throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let ready = #"{"schemaVersion":1,"runId":"run-1","sequence":1,"kind":"ready","routeRevision":1,"detail":{"published":[]}}"#
    let suspended = #"{"schemaVersion":1,"runId":"run-1","sequence":2,"kind":"suspended","routeRevision":1}"#
    let half = suspended.index(suspended.startIndex, offsetBy: suspended.count / 2)
    let script = """
        #!/bin/sh
        read line <&4
        printf '%s\\n' '\(ready)' >&4
        read line <&4
        sleep 0.2
        printf '%s' '\(suspended[..<half])' >&4
        sleep 0.3
        printf '%s\\n' '\(suspended[half...])' >&4
        read line <&4
        """
    let helper = root.appendingPathComponent("helper.sh")
    try Data(script.utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)
    let provider = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics"), confinement: { _ in },
        confineSpawn: false)
    let opened = try await provider.openSession(activation())
    _ = try await provider.activate(opened.handle)
    let suspending = Task { try await provider.suspendEgress(opened.handle, reason: "route-change") }
    for _ in 0..<60 {
        let seen = try await provider.observe(opened.handle)
        #expect(seen.phase != .failed, "\(seen)")
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let result = try await suspending.value
    #expect(result.phase == .suspended && result.helperAlive)
    let after = try await provider.observe(opened.handle)
    #expect(after.phase == .suspended)
    try? await provider.closeSession(opened.handle)
}

// C63: `observe` reads without waiting. A line the helper is still writing
// when a read finds no more bytes is kept for the next read, not dropped:
// before C63 the next read began mid-line and failed the session ("Invalid
// value around character 2", seen on KVM after 210 route changes).
@Test func aLineWrittenInTwoPartsIsNotLostBetweenObserves() async throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let ready = #"{"schemaVersion":1,"runId":"run-1","sequence":1,"kind":"ready","routeRevision":1,"detail":{"published":[]}}"#
    let open = #"{"schemaVersion":1,"runId":"run-1","sequence":2,"kind":"flow-open","routeRevision":1,"detail":{"id":1}}"#
    let half = open.index(open.startIndex, offsetBy: open.count / 2)
    let script = """
        #!/bin/sh
        read line <&4
        printf '%s\\n' '\(ready)' >&4
        sleep 0.2
        printf '%s' '\(open[..<half])' >&4
        sleep 0.3
        printf '%s\\n' '\(open[half...])' >&4
        read line <&4
        """
    let helper = root.appendingPathComponent("helper.sh")
    try Data(script.utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)
    let provider = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics"), confinement: { _ in },
        confineSpawn: false)
    let opened = try await provider.openSession(activation())
    _ = try await provider.activate(opened.handle)
    var seen = try await provider.observe(opened.handle)
    for _ in 0..<80 where seen.openedFlows == 0 && seen.phase == .active {
        try await Task.sleep(nanoseconds: 10_000_000)
        seen = try await provider.observe(opened.handle)
    }
    #expect(seen.phase == .active && seen.helperAlive, "\(seen)")
    #expect(seen.openedFlows == 1 && seen.activeFlows == 1)
    try? await provider.closeSession(opened.handle)
}

// C06A: a helper that is not App Sandboxed is refused after its `ready`
// event and before the session is active. The script helper here is run by
// /bin/sh: the wrong code identity, and no sandbox.
@Test func anUnconfinedHelperIsRefusedBeforeTheSessionIsActive() async throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let ready = #"{"schemaVersion":1,"runId":"run-1","sequence":1,"kind":"ready","routeRevision":1,"#
        + #""detail":{"published":[]}}"#
    let helper = root.appendingPathComponent("helper.sh")
    try Data("#!/bin/sh\nread line <&4\nprintf '%s\\n' '\(ready)' >&4\nread line <&4\n".utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)

    // The default check: refused, and the session is failed. (The script
    // starts unconfined, L04B3; the check is the production one.)
    let provider = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics"),
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    do {
        _ = try await provider.activate(opened.handle)
        Issue.record("an unconfined helper was activated")
    } catch let error as NetworkProviderError {
        guard case .helperFailed(let reason) = error else { Issue.record("\(error)"); return }
        #expect(reason.hasPrefix("helper is not confined: "), "\(reason)")
    }
    let observed = try await provider.observe(opened.handle)
    #expect(observed.phase == .failed && !observed.helperAlive)
    try? await provider.closeSession(opened.handle)

    // The check runs once, on the helper's own PID, after `ready`.
    let checked = PIDs()
    let accepting = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: root.appendingPathComponent("diagnostics-2"),
        confinement: { checked.append($0) }, confineSpawn: false)
    let second = try await accepting.openSession(activation())
    #expect(checked.values.isEmpty, "not checked before ready")
    _ = try? await accepting.activate(second.handle)
    #expect(checked.values == [second.helperPID])
    try? await accepting.closeSession(second.handle)
}

private final class PIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [pid_t] = []
    var values: [pid_t] { lock.withLock { stored } }
    func append(_ value: pid_t) { lock.withLock { stored.append(value) } }
}

// C06A: only the App Sandbox with client and server networking passes.
@Test func confinementRequiresTheAppSandboxAndNothingMore() throws {
    let sandbox = "com.apple.security.app-sandbox", client = "com.apple.security.network.client"
    let server = "com.apple.security.network.server", id = NetworkHelperConfinement.identifier
    try NetworkHelperConfinement.check(identifier: id, entitlements: [sandbox: true, client: true, server: true],
                                       sandboxed: true)
    try NetworkHelperConfinement.check(identifier: id, entitlements: [sandbox: true], sandboxed: true)
    let refused: [(String?, [String: Any], Bool)] = [
        (id, [sandbox: true, client: true, server: true], false),   // not sandboxed at run time
        (id, [client: true, server: true], false),                  // no entitlements: the old signing
        (id, [sandbox: false, client: true], true),
        (id, [sandbox: "true"], true),
        (id, [sandbox: true, client: true, "com.apple.security.files.user-selected.read-write": true], true),
        (id, [sandbox: true, "com.apple.security.temporary-exception.files.absolute-path.read-only": ["/"]], true),
        ("dev.koala.manager", [sandbox: true], true),
        (nil, [sandbox: true], true),
    ]
    for (identifier, entitlements, sandboxed) in refused {
        #expect(throws: NetworkProviderError.self, "\(String(describing: identifier)) \(entitlements) \(sandboxed)") {
            try NetworkHelperConfinement.check(identifier: identifier, entitlements: entitlements, sandboxed: sandboxed)
        }
    }
}

// MARK: C47 (#421): network diagnostics files

private func diagnosticsFixture(_ script: String) throws -> (root: URL, helper: URL, diagnostics: URL) {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let helper = root.appendingPathComponent("helper.sh")
    try Data(script.utf8).write(to: helper)
    #expect(chmod(helper.path, 0o700) == 0)
    return (root, helper, root.appendingPathComponent("diagnostics"))
}

private func stderrLogs(_ diagnostics: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: diagnostics.path)) ?? [])
        .filter { $0.hasSuffix(".stderr.log") }
}

// A helper that writes its usual line and ends when the manager closes the
// session leaves nothing behind.
@Test func aCleanlyClosedSessionLeavesNoDiagnosticsFile() async throws {
    let fixture = try diagnosticsFixture(
        "#!/bin/sh\necho 'level=error msg=\"cannot receive packets, disconnecting\"' >&2\ncat <&4 >/dev/null\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    #expect(stderrLogs(fixture.diagnostics).count == 1, "the file exists while the session is open")
    try await provider.closeSession(opened.handle)
    #expect(stderrLogs(fixture.diagnostics).isEmpty)
}

// A session that failed keeps what its helper said.
@Test func aFailedSessionKeepsItsDiagnosticsFile() async throws {
    let event = #"{"schemaVersion":1,"runId":"run-1","sequence":1,"kind":"closed","routeRevision":1,"#
        + #""detail":{"reason":"start-failed","error":"bind: address already in use"}}"#
    let fixture = try diagnosticsFixture(
        "#!/bin/sh\necho 'level=error msg=\"bind failed\"' >&2\nread line <&4\nprintf '%s\\n' '\(event)' >&4\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    await #expect(throws: NetworkProviderError.self) { _ = try await provider.activate(opened.handle) }
    try? await provider.closeSession(opened.handle)
    let kept = stderrLogs(fixture.diagnostics)
    #expect(kept.count == 1)
    let text = try String(contentsOf: fixture.diagnostics.appendingPathComponent(kept.first ?? "-"), encoding: .utf8)
    #expect(text.contains("bind failed"))
}

// A helper that ignores the close and has to be killed keeps its file too.
@Test func aHelperThatHadToBeKilledKeepsItsDiagnosticsFile() async throws {
    let fixture = try diagnosticsFixture(
        "#!/bin/sh\necho 'level=error msg=\"stuck\"' >&2\ntrap '' TERM\nwhile :; do sleep 1; done\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    try await provider.closeSession(opened.handle)
    #expect(stderrLogs(fixture.diagnostics).count == 1)
}

// The startup sweep removes only expired `*.stderr.log` regular files.
@Test func expiredDiagnosticsAreRemovedAndNothingElse() throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let old = Date(timeIntervalSinceNow: -48 * 3_600), cutoff = Date(timeIntervalSinceNow: -24 * 3_600)
    func make(_ name: String, modified: Date) throws {
        let url = root.appendingPathComponent(name)
        try Data("x\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
    try make("old-a.stderr.log", modified: old)
    try make("old-b.stderr.log", modified: old)
    try make("new.stderr.log", modified: Date())
    try make("old-other.log", modified: old)
    let outside = root.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    try make("outside/target.stderr.log", modified: old)
    #expect(symlink(outside.appendingPathComponent("target.stderr.log").path,
                    root.appendingPathComponent("link.stderr.log").path) == 0)
    // The link itself is old too, so only its kind keeps it.
    var times = [timespec(tv_sec: Int(old.timeIntervalSince1970), tv_nsec: 0),
                 timespec(tv_sec: Int(old.timeIntervalSince1970), tv_nsec: 0)]
    #expect(utimensat(AT_FDCWD, root.appendingPathComponent("link.stderr.log").path,
                      &times, AT_SYMLINK_NOFOLLOW) == 0)
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("dir.stderr.log"), withIntermediateDirectories: false)
    try FileManager.default.setAttributes(
        [.modificationDate: old], ofItemAtPath: root.appendingPathComponent("dir.stderr.log").path)

    #expect(DedicatedNetworkSessionProvider.removeExpiredDiagnostics(in: root, olderThan: cutoff) == 2)
    let left = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
    #expect(left == ["new.stderr.log", "old-other.log", "outside", "link.stderr.log", "dir.stderr.log"])
    #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("target.stderr.log").path))
    #expect(DedicatedNetworkSessionProvider.removeExpiredDiagnostics(
        in: root.appendingPathComponent("missing"), olderThan: cutoff) == 0)
}

// #454 review, B1 (a): a helper that fails while closing (here, exit 1 once
// its control channel ends) isn't a clean close: its stderr is kept.
@Test func aHelperThatExitsNonzeroAtCloseKeepsItsDiagnosticsFile() async throws {
    let fixture = try diagnosticsFixture(
        "#!/bin/sh\necho 'panic: close failed' >&2\ncat <&4 >/dev/null\nexit 1\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    try await provider.closeSession(opened.handle)
    let kept = stderrLogs(fixture.diagnostics)
    #expect(kept.count == 1)
    let text = try String(contentsOf: fixture.diagnostics.appendingPathComponent(kept.first ?? "-"), encoding: .utf8)
    #expect(text.contains("panic: close failed"))
}

// #454 review, B1 (b): a helper that died before the close (a crash after
// the last poll) keeps its stderr, though the session never failed.
@Test func aHelperThatDiedBeforeTheCloseKeepsItsDiagnosticsFile() async throws {
    let fixture = try diagnosticsFixture(
        "#!/bin/sh\necho 'fatal error: unexpected signal' >&2\ncat <&4 >/dev/null\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    try await provider.killHelper(opened.handle)
    try await provider.closeSession(opened.handle)
    #expect(stderrLogs(fixture.diagnostics).count == 1)
}

// #454 review, N2: a diagnostics directory that is a link is never swept.
@Test func theSweepRefusesALinkedDiagnosticsDirectory() throws {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("target")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let file = target.appendingPathComponent("old.stderr.log")
    try Data("x\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -48 * 3_600)],
                                          ofItemAtPath: file.path)
    let link = root.appendingPathComponent("diagnostics")
    #expect(symlink(target.path, link.path) == 0)
    #expect(DedicatedNetworkSessionProvider.removeExpiredDiagnostics(
        in: link, olderThan: Date(timeIntervalSinceNow: -24 * 3_600)) == 0)
    #expect(FileManager.default.fileExists(atPath: file.path))
}

// #454 review, N1: while the manager runs, opening a session sweeps expired
// files (at most hourly), never a live session's.
@Test func openingASessionSweepsExpiredDiagnosticsButNotLiveOnes() async throws {
    let fixture = try diagnosticsFixture("#!/bin/sh\necho 'running' >&2\ncat <&4 >/dev/null\nexit 1\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let first = try await provider.openSession(activation())
    // The live session's file and a leftover one, both a day old.
    let old = Date(timeIntervalSinceNow: -24 * 3_600)
    let live = fixture.diagnostics.appendingPathComponent("\(first.handle.rawValue).stderr.log")
    let leftover = fixture.diagnostics.appendingPathComponent("leftover.stderr.log")
    try Data("x\n".utf8).write(to: leftover)
    for url in [live, leftover] {
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }
    await provider.expireDiagnostics(after: 3_600)
    let second = try await provider.openSession(activation(run: "run-2"))
    let names = Set(stderrLogs(fixture.diagnostics))
    #expect(!names.contains("leftover.stderr.log"))
    #expect(names.contains(live.lastPathComponent))
    #expect(names.contains("\(second.handle.rawValue).stderr.log"))
    try await provider.closeSession(first.handle)
    try await provider.closeSession(second.handle)
}

// MARK: C57 (#472): manager.log says why a diagnostics file was kept

private final class KeptLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// Opens a session on SCRIPT, runs BEFORE, closes it, and returns the logged
/// lines and the kept file's path (or nil).
private func closeAndLog(_ script: String,
                         before: (DedicatedNetworkSessionProvider, NetworkSessionHandle) async throws -> Void = { _, _ in })
    async throws -> (lines: [String], kept: String?) {
    let fixture = try diagnosticsFixture(script)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let lines = KeptLines()
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false, log: { lines.append($0) })
    let opened = try await provider.openSession(activation())
    try await before(provider, opened.handle)
    try await provider.closeSession(opened.handle)
    return (lines.all, stderrLogs(fixture.diagnostics).first.map { fixture.diagnostics.appendingPathComponent($0).path })
}

@Test func aKeptDiagnosticsFileIsExplainedInTheLog() async throws {
    // A clean close: no file, no line.
    let clean = try await closeAndLog("#!/bin/sh\ncat <&4 >/dev/null\n")
    #expect(clean.kept == nil && clean.lines.isEmpty)

    // Exited 1 at the close.
    let nonzero = try await closeAndLog("#!/bin/sh\ncat <&4 >/dev/null\nexit 1\n")
    let file = try #require(nonzero.kept)
    #expect(nonzero.lines == ["network helper for run run-1 exited 1; kept its diagnostics file \(file)"])

    // Killed with SIGKILL before the close.
    let killed = try await closeAndLog("#!/bin/sh\ncat <&4 >/dev/null\n") { provider, handle in
        try await provider.killHelper(handle)
    }
    #expect(killed.lines.count == 1 && killed.kept != nil)
    #expect(killed.lines.first?.hasPrefix("network helper for run run-1 ended by signal 9; kept its diagnostics file ") == true)

    // Ignored the close and SIGTERM: stopped with SIGKILL.
    let stuck = try await closeAndLog("#!/bin/sh\ntrap '' TERM\nwhile :; do sleep 1; done\n")
    #expect(stuck.lines.count == 1 && stuck.kept != nil)
    #expect(stuck.lines.first?.contains("did not end within 2 s of the close; stopped with SIGKILL; kept") == true)
}

@Test func theHelpersOwnWordsCantForgeALogLine() {
    #expect(DedicatedNetworkSessionProvider.howItEnded(
        .exited(0), stoppedWith: nil, closeReason: "error\n2026-01-01 [koala-manager] forged", failure: nil)
        == "exited 0, saying error\\u{a}2026-01-01 [koala-manager] forged")
    #expect(DedicatedNetworkSessionProvider.howItEnded(
        .exited(0), stoppedWith: nil, closeReason: "control-closed", failure: "bind\r\tfailed")
        == "exited 0, after the session failed (bind\\u{d}\\u{9}failed)")
    // C1 controls (CSI), Unicode line separators and bidi overrides too.
    #expect(DedicatedNetworkSessionProvider.logSafe("a\u{9b}31mb\u{2028}c\u{202e}d\u{85}e")
            == "a\\u{9b}31mb\\u{2028}c\\u{202e}d\\u{85}e")
    #expect(DedicatedNetworkSessionProvider.logSafe(String(repeating: "x", count: 300)).count == 200)
    #expect(DedicatedNetworkSessionProvider.howItEnded(.reapedElsewhere, stoppedWith: nil,
                                                       closeReason: nil, failure: nil)
        == "ended, its status collected elsewhere")
    #expect(DedicatedNetworkSessionProvider.howItEnded(.running, stoppedWith: "SIGTERM",
                                                       closeReason: nil, failure: nil)
        == "did not end within 2 s of the close; stopped with SIGTERM")
}

// MARK: W19B F1: a helper's refusal reaches the start's error

// A helper that refuses its activation says why on stderr and exits: the
// activation fails with that line, not "lifecycle EOF".
@Test func aHelperThatRefusesItsActivationIsQuoted() async throws {
    let fixture = try diagnosticsFixture(
        "#!/bin/sh\nread line <&4\n"
        + "echo 'koala-net: domain \"*.github.io\" is a public suffix: grant a host under it' >&2\nexit 1\n")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: fixture.helper, diagnosticsRoot: fixture.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    await #expect(throws: NetworkProviderError.helperFailed(
        "refused the activation: domain \"*.github.io\" is a public suffix: grant a host under it")) {
        _ = try await provider.activate(opened.handle)
    }
    try? await provider.closeSession(opened.handle)
}

// With nothing on stderr the error stays "lifecycle EOF"; controls in the
// helper's line are replaced, and only the first koala-net line counts.
@Test func aSilentHelperStillEndsWithLifecycleEOFAndControlsAreReplaced() async throws {
    let silent = try diagnosticsFixture("#!/bin/sh\nread line <&4\nexit 1\n")
    defer { try? FileManager.default.removeItem(at: silent.root) }
    let provider = try DedicatedNetworkSessionProvider(
        helper: silent.helper, diagnosticsRoot: silent.diagnostics,
        confinement: NetworkHelperConfinement.verify, confineSpawn: false)
    let opened = try await provider.openSession(activation())
    await #expect(throws: NetworkProviderError.helperFailed("lifecycle EOF")) {
        _ = try await provider.activate(opened.handle)
    }
    try? await provider.closeSession(opened.handle)

    let file = silent.root.appendingPathComponent("stderr.log")
    try Data("level=info msg=x\nkoala-net: bad \u{1b}[31mred\u{1b}[0m\u{2028}x\nkoala-net: second\n".utf8).write(to: file)
    #expect(DedicatedNetworkSessionProvider.refusal(file) == "bad ?[31mred?[0m?x")
    try Data("level=info msg=only\n".utf8).write(to: file)
    #expect(DedicatedNetworkSessionProvider.refusal(file) == nil)
    #expect(DedicatedNetworkSessionProvider.refusal(silent.root.appendingPathComponent("missing")) == nil)
}
