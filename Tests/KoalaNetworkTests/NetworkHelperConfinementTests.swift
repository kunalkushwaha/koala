// L04B3: the real koala-net, started by the provider. Confined, it reaches
// ready and the manager's check accepts it; started unconfined, it refuses
// before reading any guest frame, with its reason. scripts/check-linux.sh
// builds koala-net (pinned Go) and sets KOALA_NET_HELPER; without it these
// are skipped and listed. L04B3_LEARN_SYSCALLS=1 runs the confined case with
// every syscall allowed (scripts/learn-network-helper-syscalls.sh).
#if os(Linux)
import Foundation
import KoalaSystem
import Testing
@_spi(Testing) @testable import KoalaNetwork

private let helperPath = ProcessInfo.processInfo.environment["KOALA_NET_HELPER"]
private let helperBuilt = helperPath.map { FileManager.default.isExecutableFile(atPath: $0) } ?? false

/// A loopback port that was free a moment ago.
private func freePort() -> UInt16 {
    let fd = socket(AF_INET, LibC.streamSocket, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(fd, $0, length)
            return getsockname(fd, $0, &length)
        }
    }
    return UInt16(bigEndian: address.sin_port)
}

private func realActivation(run: String) -> NetworkActivation {
    NetworkActivation(
        vmId: "vm-l04b3", runId: run, specGeneration: 1, routeRevision: 1,
        policyDigest: "sha256:" + String(repeating: "3", count: 64),
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        prohibitedPrefixes: ["10.0.0.0/8"],
        grants: [NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 443)],
        aliases: [], quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2),
        publish: [NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1",
                                       hostPort: freePort(), guestPort: 8080)])
}

private func scratch() throws -> URL {
    let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return root
}

@Suite(.serialized, .enabled(if: helperBuilt, "needs koala-net built (KOALA_NET_HELPER; scripts/check-linux.sh builds it)"))
struct NetworkHelperConfinementTests {
    @Test func theRealHelperRunsConfinedAndTheManagerAcceptsIt() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let learning = ProcessInfo.processInfo.environment["L04B3_LEARN_SYSCALLS"] == "1"
        let provider = try DedicatedNetworkSessionProvider(
            helper: URL(fileURLWithPath: helperPath!), diagnosticsRoot: root.appendingPathComponent("diagnostics"),
            confinement: NetworkHelperConfinement.verify, confineSpawn: true,
            spawnSyscalls: learning ? allSyscallNames() : nil)
        let opened = try await provider.openSession(realActivation(run: "run-confined"))
        let active = try await provider.activate(opened.handle)
        #expect(active.phase == .active && active.helperAlive)
        #expect(active.published.count == 1 && active.published.first?.hostAddress == "127.0.0.1")
        #expect(isConfinedChild(pid: opened.helperPID))
        // The published listener answers on the host (the helper accepts it).
        let port = try #require(active.published.first?.hostPort)
        let connected = try connectLoopback(port: port)
        #expect(connected, "the published port did not accept")
        try await provider.closeSession(opened.handle)
    }

    @Test func theRealHelperRefusesToRunUnconfined() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = try DedicatedNetworkSessionProvider(
            helper: URL(fileURLWithPath: helperPath!), diagnosticsRoot: root.appendingPathComponent("diagnostics"),
            confinement: NetworkHelperConfinement.verify, confineSpawn: false)
        let opened = try await provider.openSession(realActivation(run: "run-unconfined"))
        do {
            _ = try await provider.activate(opened.handle)
            Issue.record("an unconfined koala-net became active")
        } catch let error as NetworkProviderError {
            guard case .helperFailed(let reason) = error else { Issue.record("\(error)"); return }
            #expect(reason.contains("start-failed") && reason.contains("koala-net is not confined"), "\(reason)")
        }
        try? await provider.closeSession(opened.handle)
    }
}

private func connectLoopback(port: UInt16) throws -> Bool {
    let fd = socket(AF_INET, LibC.streamSocket, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}
#endif
