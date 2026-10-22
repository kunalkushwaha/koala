#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import KoalaConfiguration
@_spi(Testing) import KoalaNetwork
#if os(macOS)
import KoalaSandboxSupport
#endif

// L08C3: the host's live IPv4 routes, as the classifier reads them here.
private func hostRoutes() throws -> [HostRouteEntry] {
    #if os(macOS)
    try HostRouteTableParser.parse(try HostRouteScanner.routeTable(), interfaceName: HostRouteScanner.interfaceName)
    #else
    HostRouteScanner.entries(try HostRouteScanner.kernelRoutes(), interfaceName: HostRouteScanner.interfaceName)
    #endif
}

// L08C3: a VPN-like route (10.250.0.0/16), named and flagged as this host's
// classifier sees one: utun on macOS, tun on Linux.
#if os(macOS)
private let vpnRoute = HostRouteEntry(destination: 0x0AFA_0000, prefixLength: 16, flags: RTF_UP | RTF_STATIC, interface: "utun9")
#else
private let vpnRoute = HostRouteEntry(destination: 0x0AFA_0000, prefixLength: 16,
                                      flags: HostRouteClassifier.linuxUsableRoute, interface: "tun9")
#endif

// L08C3: lsof's path on this host.
#if os(macOS)
private let lsofPath = "/usr/sbin/lsof"
#else
private let lsofPath = "/usr/bin/lsof"
#endif

private struct SuiteReport: Codable {
    let schemaVersion: Int
    let activationBeforeTraffic: Bool
    let malformedFrameDenied: Bool
    let suspendResumeAcknowledged: Bool
    let aggregateQuotaRejected: Bool
    let unsupportedGrantRejected: Bool
    let staleHandleRejected: Bool
    let runReuseRejected: Bool
    let helperFailureContained: Bool
    let packetAuthorityRevoked: Bool
    let workerLossRevoked: Bool
    let protocolViolationRevoked: Bool
    let descriptorCanaryAbsent: Bool
    let reservationsReleased: Bool
    let firstPID: Int32
    let secondPID: Int32
    let finalSecond: NetworkSessionObservation
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.contains("--production") {
                try maliciousHelper(); return
            }
            if arguments.count == 3, arguments[0] == "published" {
                let report = try await published(helper: URL(fileURLWithPath: arguments[1]),
                                                 work: URL(fileURLWithPath: arguments[2]))
                FileHandle.standardOutput.write(
                    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) + Data([0x0a]))
                return
            }
            if arguments.count == 3, arguments[0] == "compiled" {
                let report = try await compiled(helper: URL(fileURLWithPath: arguments[1]),
                                                work: URL(fileURLWithPath: arguments[2]))
                FileHandle.standardOutput.write(
                    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) + Data([0x0a]))
                return
            }
            #if os(macOS)
            if arguments.count >= 4, arguments[0] == "confinement" {
                let report = try await confinement(
                    sandboxed: URL(fileURLWithPath: arguments[1]), bare: URL(fileURLWithPath: arguments[2]),
                    work: URL(fileURLWithPath: arguments[3]), targets: Array(arguments.dropFirst(4)))
                FileHandle.standardOutput.write(
                    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) + Data([0x0a]))
                return
            }
            #endif
            if arguments.count == 1, arguments[0] == "routes-snapshot" {
                FileHandle.standardOutput.write(try routesSnapshot() + Data([0x0a]))
                return
            }
            if arguments.count == 3, arguments[0] == "routes" {
                let report = try await routes(helper: URL(fileURLWithPath: arguments[1]),
                                              work: URL(fileURLWithPath: arguments[2]))
                FileHandle.standardOutput.write(
                    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) + Data([0x0a]))
                return
            }
            guard arguments.count == 3, arguments[0] == "suite" else { usage() }
            let report = try await suite(
                helper: URL(fileURLWithPath: arguments[1]),
                work: URL(fileURLWithPath: arguments[2]))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report) + Data([0x0a]))
        } catch {
            FileHandle.standardError.write(Data("koala-network-fixture: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func activation(
        _ run: String, flows: Int = 2, pendingDials: Int = 1
    ) -> NetworkActivation {
        NetworkActivation(
            vmId: "vm-\(run)", runId: run, specGeneration: 1, routeRevision: 1,
            policyDigest: "sha256:" + String(repeating: "3", count: 64),
            guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
            gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
            prohibitedPrefixes: ["0.0.0.0/0"],
            grants: [NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 443)],
            aliases: [], quotas: NetworkQuotas(
                maxFlows: flows, maxPendingDials: pendingDials))
    }

    /// S01C1: the live host scan (unprivileged), for independent comparison
    /// with `netstat -rn -f inet` and `ifconfig`.
    /// L08C3: on Linux the kernel's IPv4 table comes from rtnetlink, for
    /// comparison with `ip -4 route` and `ip -4 addr`.
    private static func routesSnapshot() throws -> Data {
        let routes = try hostRoutes()
        let value = HostRouteClassifier.classify(interfaces: HostRouteScanner.interfaces(), routes: routes)
        let object: [String: Any] = [
            "prohibitedPrefixes": value.prohibitedPrefixes, "hostPrefixes": value.hostPrefixes,
            "protectedPrefixes": value.protectedPrefixes, "vpnInterfaces": value.vpnInterfaces,
            "routes": routes.map {
                ["destination": HostRouteClassifier.format($0.destination), "prefixLength": $0.prefixLength,
                 "flags": Int($0.flags), "interface": $0.interface] as [String: Any]
            },
            "interfaces": HostRouteScanner.interfaces().map {
                ["interface": $0.interface, "address": HostRouteClassifier.format($0.address),
                 "mask": HostRouteClassifier.format($0.mask)]
            },
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    /// S01C1 AC1/AC3 with real helpers: two sessions under the session table
    /// move through revisions in order; uncertainty keeps both suspended;
    /// a helper killed before a transition fails only its own session.
    private static func routes(helper: URL, work: URL) async throws -> [String: Any] {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: work.appendingPathComponent("diagnostics"),
            limits: NetworkProviderLimits(
                maxSessions: 3, maxAggregateFlows: 768, maxAggregatePendingDials: 96,
                maxAggregateSocketBytes: 96 << 20, maxAggregateDescriptors: 15))
        let host = try HostRouteScanner.classify()
        var revisions = HostRouteRevisions(initial: host)
        let table = NetworkSessionTable(provider: provider, routes: revisions.current)
        _ = try await table.open(vmID: "vm-a", runID: "run-a", specGeneration: 1,
                                 network: VMNetwork(internet: true, allow: [], publish: []))
        _ = try await table.open(vmID: "vm-b", runID: "run-b", specGeneration: 1, network: VMNetwork(
            internet: false, allow: [.hostService(address: "127.0.0.1", protocolName: "tcp", ports: [8080])],
            publish: []))
        // S01C3: a session with a loopback publication on an ephemeral port
        // (the service journey's shape) moves through the same transitions.
        _ = try await table.open(vmID: "vm-c", runID: "run-c", specGeneration: 1, network: VMNetwork(
            internet: true, allow: [], publish: [VMPublishedPort(protocol: "tcp", hostPort: 0, guestPort: 8080)]))
        func observe(_ run: String) async -> [String: Any] {
            guard let handle = await table.handle(runID: run),
                  let value = try? await provider.observe(handle) else { return ["phase": "gone"] }
            return ["phase": value.phase.rawValue, "routeRevision": Int(value.routeRevision),
                    "helperAlive": value.helperAlive, "helperPID": Int(value.helperPID)]
        }
        func phase(_ name: String) async -> [String: Any] {
            func state(_ run: String) async -> String {
                guard let value = await table.state(runID: run) else { return "none" }
                return "\(value.phase.rawValue)@\(value.revision)"
            }
            let sessions: [String: String] = [
                "a": await state("run-a"), "b": await state("run-b"), "c": await state("run-c")]
            return ["step": name, "a": await observe("run-a"), "b": await observe("run-b"),
                    "c": await observe("run-c"), "table": sessions]
        }
        var steps: [[String: Any]] = [await phase("activated")]
        // A VPN-like route appears: revision 2 everywhere, acknowledged.
        let vpn = HostRouteClassifier.classify(interfaces: HostRouteScanner.interfaces(), routes: [vpnRoute] + (try hostRoutes()))
        await table.routeEvent(.snapshot(revisions.next(vpn, afterUncertainty: false)!))
        await table.settle()
        steps.append(await phase("revision-2"))
        // Uncertainty with no snapshot: both stay suspended.
        await table.routeEvent(.uncertain("fixture notification overflow"))
        await table.settle()
        try await Task.sleep(for: .seconds(1))
        steps.append(await phase("uncertain"))
        await table.routeEvent(.snapshot(revisions.next(host, afterUncertainty: true)!))
        await table.settle()
        steps.append(await phase("revision-3"))
        // Helper A dies; the next transition fails A alone.
        let killedPID = (await observe("run-a"))["helperPID"] as? Int ?? 0
        if let handle = await table.handle(runID: "run-a") { try await provider.killHelper(handle) }
        try await Task.sleep(for: .milliseconds(300))
        await table.routeEvent(.snapshot(revisions.next(host, afterUncertainty: true)!))
        await table.settle()
        let failed = await table.failedRuns()
        steps.append(await phase("revision-4"))
        await table.close(runID: "run-a"); await table.close(runID: "run-b"); await table.close(runID: "run-c")
        return ["steps": steps, "failedRuns": failed, "killedPID": killedPID,
                "killedAlive": kill(pid_t(killedPID), 0) == 0,
                "vpnPrefixPresent": vpn.prohibitedPrefixes.contains("10.250.0.0/16")]
    }

    /// S01A2: compiled activations are accepted and activated by the real
    /// helper; a refused policy fails in the compiler before any helper runs.
    private static func compiled(helper: URL, work: URL) async throws -> [String: Any] {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: work.appendingPathComponent("diagnostics"),
            limits: NetworkProviderLimits(
                maxSessions: 1, maxAggregateFlows: 8, maxAggregatePendingDials: 4,
                maxAggregateSocketBytes: 32 << 20, maxAggregateDescriptors: 10))
        let routes = NetworkRouteSnapshot(
            routeRevision: 3, prohibitedPrefixes: ["192.168.1.0/24"],
            protectedPrefixes: ["192.168.127.0/24", "10.88.0.0/16"], hostPrefixes: ["192.168.1.5/32"])
        let cases: [(String, VMNetwork)] = [
            ("grants-internet-off", VMNetwork(internet: false, allow: [
                .hostService(address: "127.0.0.1", protocolName: "tcp", ports: [8080, 8443]),
                .lan(cidr: "192.168.1.0/24", protocolName: "udp", ports: [5353]),
                .hostService(address: "192.168.1.5", protocolName: "tcp", ports: [22]),
            ], publish: [])),
            ("internet-only", VMNetwork(internet: true, allow: [], publish: [])),
            ("full-alias-range", VMNetwork(internet: true, allow: (1...254).map {
                .hostService(address: "93.184.0.\($0)", protocolName: "tcp", ports: [443])
            }, publish: [])),
        ]
        var results: [[String: Any]] = []
        for (index, (name, network)) in cases.enumerated() {
            let policy = try NetworkPolicyCompiler.compile(network, routes: routes)
            let activation = policy.activation(
                vmId: "vm-\(name)", runId: "run-\(name)", specGeneration: 1, routes: routes,
                guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
                gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
                quotas: NetworkQuotas(maxFlows: 4, maxPendingDials: 2))
            let opened = try await provider.openSession(activation)
            let active = try await provider.activate(opened.handle)
            try await provider.closeSession(opened.handle)
            results.append(["case": name, "index": index, "grants": activation.grants.count,
                            "aliases": activation.aliases.count, "digest": policy.digest,
                            "helperPhase": active.phase.rawValue, "helperPID": Int(active.helperPID)])
        }
        var refused: [String: Any] = [:]
        do {
            _ = try NetworkPolicyCompiler.compile(VMNetwork(internet: true, allow: [
                .lan(cidr: "10.0.0.0/8", protocolName: "tcp", ports: [22])], publish: []), routes: routes)
        } catch let error as NetworkPolicyError {
            refused = ["pointer": error.pointer, "reason": error.reason]
        }
        return ["cases": results, "refused": refused]
    }

    /// S01B1: a compiled publication is bound by the real helper before
    /// ready; the provider reports actual ports; close releases them; a
    /// collision fails activation and leaves no listener behind.
    private static func published(helper: URL, work: URL) async throws -> [String: Any] {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: work.appendingPathComponent("diagnostics"),
            limits: NetworkProviderLimits(
                maxSessions: 2, maxAggregateFlows: 16, maxAggregatePendingDials: 8,
                maxAggregateSocketBytes: 64 << 20, maxAggregateDescriptors: 20))
        let routes = NetworkRouteSnapshot(routeRevision: 1, prohibitedPrefixes: [],
                                          protectedPrefixes: ["192.168.127.0/24"], hostPrefixes: [])
        func session(_ run: String, _ publish: [VMPublishedPort]) async throws
            -> (NetworkSessionOpenResult, Result<NetworkSessionObservation, Error>) {
            let policy = try NetworkPolicyCompiler.compile(
                VMNetwork(internet: false, allow: [], publish: publish), routes: routes)
            let activation = policy.activation(
                vmId: "vm-\(run)", runId: run, specGeneration: 1, routes: routes,
                guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
                gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
                quotas: NetworkQuotas(maxFlows: 4, maxPendingDials: 2))
            let opened = try await provider.openSession(activation)
            do {
                let active = try await provider.activate(opened.handle)
                return (opened, .success(active))
            } catch { return (opened, .failure(error)) }
        }
        func describe(_ ports: [NetworkPublishedPort]) -> [[String: Any]] {
            ports.map { ["protocol": $0.protocolName.rawValue, "scope": $0.scope.rawValue,
                         "hostAddress": $0.hostAddress, "hostPort": Int($0.hostPort), "guestPort": Int($0.guestPort)] }
        }
        let (opened, result) = try await session("run-published", [
            VMPublishedPort(protocol: "tcp", hostPort: 0, guestPort: 80),
            VMPublishedPort(protocol: "udp", hostPort: 0, guestPort: 53),
            VMPublishedPort(protocol: "tcp", hostAddress: "::1", hostPort: 0, guestPort: 8080),
        ])
        let active = try result.get()
        let ports = describe(active.published)
        let ownedWhileActive = try process(lsofPath, ["-nP", "-a", "-p", "\(active.helperPID)", "-i"])
        try await provider.closeSession(opened.handle)
        try await Task.sleep(nanoseconds: 300_000_000)
        let ownedAfterClose = (try? process(lsofPath, ["-nP", "-a", "-p", "\(active.helperPID)", "-i"])) ?? ""

        // A collision: the first entry is free, the second is held.
        #if os(macOS)
        let holder = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let holder = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        #if os(macOS)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(holder, $0, length) } }
        _ = listen(holder, 1)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(holder, $0, &length) }
        }
        let heldPort = Int(UInt16(bigEndian: address.sin_port))
        let freePort = (ports.first?["hostPort"] as? Int) ?? 0  // released by the close above
        let (collisionOpened, collision) = try await session("run-collision", [
            VMPublishedPort(protocol: "tcp", hostPort: freePort, guestPort: 80),
            VMPublishedPort(protocol: "tcp", hostPort: heldPort, guestPort: 81),
        ])
        var collisionError = ""
        if case .failure(let error) = collision { collisionError = String(describing: error) }
        let failedObservation = try? await provider.observe(collisionOpened.handle)
        close(holder)
        return [
            "published": ports, "helperPID": Int(active.helperPID),
            "lsofWhileActive": ownedWhileActive, "lsofAfterClose": ownedAfterClose,
            "collision": ["heldPort": heldPort, "freePort": freePort, "error": collisionError,
                          "phase": failedObservation?.phase.rawValue ?? "unobservable",
                          "published": describe(failedObservation?.published ?? []),
                          "helperPID": Int(collisionOpened.helperPID)],
        ]
    }

    #if os(macOS)
    /// C06A: a session with the App Sandboxed helper (publishing a loopback
    /// port, which needs `network.server`) activates; while it runs, the
    /// kernel's sandbox check denies it each TARGET, which this unsandboxed
    /// fixture can open. The same helper signed bare is refused.
    private static func confinement(sandboxed: URL, bare: URL, work: URL, targets: [String]) async throws -> [String: Any] {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let routes = NetworkRouteSnapshot(routeRevision: 1, prohibitedPrefixes: [],
                                          protectedPrefixes: ["192.168.127.0/24"], hostPrefixes: [])
        let policy = try NetworkPolicyCompiler.compile(
            VMNetwork(internet: true, allow: [], publish: [VMPublishedPort(protocol: "tcp", hostPort: 0, guestPort: 80)]),
            routes: routes)
        func session(_ helper: URL, _ name: String) async throws
            -> (DedicatedNetworkSessionProvider, NetworkSessionOpenResult, Result<NetworkSessionObservation, Error>) {
            let provider = try DedicatedNetworkSessionProvider(
                helper: helper, diagnosticsRoot: work.appendingPathComponent("diagnostics-\(name)"))
            let activation = policy.activation(
                vmId: "vm-\(name)", runId: "run-\(name)", specGeneration: 1, routes: routes,
                guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
                gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
                quotas: NetworkQuotas(maxFlows: 4, maxPendingDials: 2))
            let opened = try await provider.openSession(activation)
            do {
                let active = try await provider.activate(opened.handle)
                return (provider, opened, .success(active))
            } catch { return (provider, opened, .failure(error)) }
        }

        let (provider, opened, result) = try await session(sandboxed, "sandboxed")
        var report: [String: Any] = ["helperPID": Int(opened.helperPID)]
        switch result {
        case .success(let active):
            let pid = active.helperPID
            report["activated"] = active.phase == .active
            report["published"] = active.published.map { "\($0.hostAddress):\($0.hostPort)" }
            report["sandboxed"] = koala_sandbox_is_sandboxed(pid) == 1
            report["targets"] = targets.map { path -> [String: Any] in
                let descriptor = open(path, O_RDONLY | O_CLOEXEC)
                if descriptor >= 0 { close(descriptor) }
                return ["path": path, "fixtureCanOpen": descriptor >= 0,
                        "readDenied": koala_sandbox_check_path(pid, "file-read-data", path) == 1,
                        "writeDenied": koala_sandbox_check_path(pid, "file-write-data", path) == 1]
            }
            // A control: a system file every sandboxed process may read.
            report["systemReadDenied"] = koala_sandbox_check_path(
                pid, "file-read-data", "/System/Library/CoreServices/SystemVersion.plist") == 1
        case .failure(let error):
            report["activated"] = false; report["error"] = String(describing: error)
        }
        try? await provider.closeSession(opened.handle)

        let (bareProvider, bareOpened, bareResult) = try await session(bare, "bare")
        if case .failure(let error) = bareResult { report["bareError"] = String(describing: error) }
        else { report["bareError"] = NSNull() }
        let observed = try? await bareProvider.observe(bareOpened.handle)
        report["barePhase"] = observed?.phase.rawValue ?? "unobservable"
        report["bareHelperAlive"] = observed?.helperAlive ?? true
        // The provider terminated it; the provider reaps it on close, so
        // until then it may be a zombie.
        var exited = false
        for _ in 0..<200 where !exited {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            exited = proc_pidinfo(bareOpened.helperPID, PROC_PIDTBSDINFO, 0, &info, size) != size
                || info.pbi_status == UInt32(SZOMB)
            if !exited { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        report["bareProcessExited"] = exited
        try? await bareProvider.closeSession(bareOpened.handle)
        return report
    }
    #endif

    private static func suite(helper: URL, work: URL) async throws -> SuiteReport {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let diagnostics = work.appendingPathComponent("diagnostics")
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: diagnostics,
            limits: NetworkProviderLimits(
                maxSessions: 2, maxAggregateFlows: 4, maxAggregatePendingDials: 2,
                maxAggregateSocketBytes: 32 << 20, maxAggregateDescriptors: 10))

        let canary = work.appendingPathComponent("descriptor-canary")
        FileManager.default.createFile(atPath: canary.path, contents: Data("secret-canary".utf8))
        let canaryFD = open(canary.path, O_RDONLY | O_CLOEXEC)
        guard canaryFD >= 0 else { throw NetworkProviderError.system("open canary", errno) }
        defer { close(canaryFD) }

        let first = try await provider.openSession(activation("run-a"))
        let firstPacketFD = first.packetEndpoint.fileHandle.fileDescriptor
        let before = try await provider.observe(first.handle)
        let activationBeforeTraffic = before.phase == .opened && before.lastSequence == 0
        let firstActive = try await provider.activate(first.handle)
        guard firstActive.phase == .active else { throw NetworkProviderError.helperFailed("first activation") }

        var malformed = Data(repeating: 0, count: 34)
        malformed[12] = 0x08; malformed[13] = 0x00; malformed[14] = 0x45
        malformed[16] = 0; malformed[17] = 20
        try first.packetEndpoint.fileHandle.write(contentsOf: malformed)
        try await Task.sleep(for: .milliseconds(100))
        let afterFrame = try await provider.observe(first.handle)
        let malformedFrameDenied = afterFrame.denialEvents > 0

        let suspended = try await provider.suspendEgress(first.handle, reason: "fixture-route-change")
        let resumed = try await provider.resumeEgress(
            first.handle, routeRevision: 2, prohibitedPrefixes: ["0.0.0.0/0"],
            protectedPrefixes: [], hostPrefixes: [], policyDigest: activation("run-a").policyDigest)
        let suspendResumeAcknowledged = suspended.phase == .suspended
            && resumed.phase == .active && resumed.routeRevision == 2

        let second = try await provider.openSession(activation("run-b"))
        _ = try await provider.activate(second.handle)
        var sessionQuotaRejected = false
        do { _ = try await provider.openSession(activation("run-c")) }
        catch NetworkProviderError.resourceExhausted { sessionQuotaRejected = true }
        let flowQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("flow-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 1,
                maxAggregatePendingDials: 2, maxAggregateSocketBytes: 32 << 20,
                maxAggregateDescriptors: 10), activation: activation("run-flow"))
        let pendingQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("pending-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 4,
                maxAggregatePendingDials: 1, maxAggregateSocketBytes: 32 << 20,
                maxAggregateDescriptors: 10),
            activation: activation("run-pending", flows: 2, pendingDials: 2))
        let socketQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("socket-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 4,
                maxAggregatePendingDials: 2, maxAggregateSocketBytes: 1,
                maxAggregateDescriptors: 10), activation: activation("run-socket"))
        let descriptorQuotaRejected = try await admissionRejected(
            helper: helper, root: work.appendingPathComponent("descriptor-limit"),
            limits: NetworkProviderLimits(maxSessions: 2, maxAggregateFlows: 4,
                maxAggregatePendingDials: 2, maxAggregateSocketBytes: 32 << 20,
                maxAggregateDescriptors: 4), activation: activation("run-fd"))
        let aggregateQuotaRejected = sessionQuotaRejected && flowQuotaRejected
            && pendingQuotaRejected && socketQuotaRejected && descriptorQuotaRejected

        var unsupportedGrantRejected = false
        let unsupported = NetworkActivation(
            vmId: "vm-unsupported", runId: "run-unsupported", specGeneration: 1,
            routeRevision: 1, policyDigest: "sha256:" + String(repeating: "4", count: 64),
            guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
            gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
            prohibitedPrefixes: ["0.0.0.0/0"],
            grants: [NetworkGrant(protocolName: .tcp, address: "::1", port: 443)],
            aliases: [], quotas: NetworkQuotas(maxFlows: 1, maxPendingDials: 1))
        do { _ = try await provider.openSession(unsupported) }
        catch NetworkProviderError.invalidActivation { unsupportedGrantRejected = true }

        let lsof = try process(lsofPath, ["-p", "\(first.helperPID)"])
        let descriptorCanaryAbsent = !lsof.contains(canary.path)

        try await provider.killHelper(first.handle)
        var failedFirst = try await provider.observe(first.handle)
        for _ in 0..<100 where failedFirst.phase != .failed {
            try await Task.sleep(for: .milliseconds(10))
            failedFirst = try await provider.observe(first.handle)
        }
        let secondAfterKill = try await provider.observe(second.handle)
        let helperFailureContained = failedFirst.phase == .failed
            && secondAfterKill.phase == .active && secondAfterKill.helperAlive
        let packetAuthorityRevoked = fcntl(firstPacketFD, F_GETFD) == -1 && errno == EBADF

        try await provider.closeSession(first.handle)
        var staleHandleRejected = false
        do { _ = try await provider.observe(first.handle) }
        catch NetworkProviderError.staleHandle { staleHandleRejected = true }

        var runReuseRejected = false
        do { _ = try await provider.openSession(activation("run-a")) }
        catch NetworkProviderError.invalidActivation { runReuseRejected = true }

        try await provider.closeSession(second.handle)
        let loss = try await provider.openSession(activation("run-loss"))
        _ = try await provider.activate(loss.handle)
        try await provider.dropWorkerAuthority(loss.handle)
        var lossObservation = try await provider.observe(loss.handle)
        for _ in 0..<200 where lossObservation.phase != .failed {
            try await Task.sleep(for: .milliseconds(10))
            lossObservation = try await provider.observe(loss.handle)
        }
        let workerLossRevoked = lossObservation.phase == .failed
        try await provider.closeSession(loss.handle)
        let reservation = await provider.aggregateReservation()
        let maliciousProvider = try DedicatedNetworkSessionProvider(
            helper: URL(fileURLWithPath: CommandLine.arguments[0]),
            diagnosticsRoot: work.appendingPathComponent("malicious-diagnostics"),
            limits: NetworkProviderLimits(maxSessions: 1, maxAggregateFlows: 2,
                maxAggregatePendingDials: 1, maxAggregateSocketBytes: 16 << 20,
                maxAggregateDescriptors: 5))
        let malicious = try await maliciousProvider.openSession(activation("run-malicious"))
        let maliciousPacketFD = malicious.packetEndpoint.fileHandle.fileDescriptor
        var protocolViolationRevoked = false
        do { _ = try await maliciousProvider.activate(malicious.handle) }
        catch NetworkProviderError.protocolViolation {
            let observed = try await maliciousProvider.observe(malicious.handle)
            protocolViolationRevoked = observed.phase == .failed && !observed.helperAlive
                && fcntl(maliciousPacketFD, F_GETFD) == -1 && errno == EBADF
        }
        try await maliciousProvider.closeSession(malicious.handle)
        let finalSecond = secondAfterKill
        return SuiteReport(
            schemaVersion: 1, activationBeforeTraffic: activationBeforeTraffic,
            malformedFrameDenied: malformedFrameDenied,
            suspendResumeAcknowledged: suspendResumeAcknowledged,
            aggregateQuotaRejected: aggregateQuotaRejected,
            unsupportedGrantRejected: unsupportedGrantRejected,
            staleHandleRejected: staleHandleRejected, runReuseRejected: runReuseRejected,
            helperFailureContained: helperFailureContained,
            packetAuthorityRevoked: packetAuthorityRevoked,
            workerLossRevoked: workerLossRevoked,
            protocolViolationRevoked: protocolViolationRevoked,
            descriptorCanaryAbsent: descriptorCanaryAbsent,
            reservationsReleased: reservation == (0, 0, 0, 0),
            firstPID: first.helperPID, secondPID: second.helperPID, finalSecond: finalSecond)
    }

    private static func admissionRejected(
        helper: URL, root: URL, limits: NetworkProviderLimits,
        activation: NetworkActivation
    ) async throws -> Bool {
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: root, limits: limits)
        do { _ = try await provider.openSession(activation); return false }
        catch NetworkProviderError.resourceExhausted { return true }
    }

    private static func maliciousHelper() throws {
        var activation = Data(), byte: UInt8 = 0
        while read(4, &byte, 1) == 1, byte != 0x0a {
            activation.append(byte)
            if activation.count > 1 << 20 { exit(2) }
        }
        let object = try JSONSerialization.jsonObject(with: activation) as? [String: Any]
        guard let runID = object?["runId"] as? String else { exit(2) }
        let event = Data("{\"schemaVersion\":1,\"runId\":\"\(runID)\",\"sequence\":1,\"kind\":\"ready\",\"routeRevision\":1.5}\n".utf8)
        try event.withUnsafeBytes { bytes in
            guard write(4, bytes.baseAddress, bytes.count) == bytes.count else {
                throw NetworkProviderError.system("malicious event", errno)
            }
        }
        while true { pause() }
    }

    private static func process(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(); let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private static func usage() -> Never {
        FileHandle.standardError.write(Data("usage: koala-network-fixture suite HELPER WORK\n".utf8))
        exit(64)
    }
}
