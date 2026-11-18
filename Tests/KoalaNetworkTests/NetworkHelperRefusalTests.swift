// #485 N1: the real koala-net, refusing its activation, says why before its
// lifecycle closes, so the manager quotes the refusal rather than "lifecycle
// EOF". The activation's domain grant is one only koala-net refuses (the
// manager's list would refuse it earlier, at create, when the lists agree).
// koala-net checks it before its own confinement, so the helper is spawned
// unconfined on either platform. Needs KOALA_NET_HELPER, as
// NetworkHelperConfinementTests does; without it the suite is skipped.
import Foundation
import KoalaSystem
import Testing
@_spi(Testing) @testable import KoalaNetwork

private let refusalHelper = ProcessInfo.processInfo.environment["KOALA_NET_HELPER"]
private let refusalHelperBuilt = refusalHelper.map { FileManager.default.isExecutableFile(atPath: $0) } ?? false

@Suite(.serialized, .enabled(if: refusalHelperBuilt, "needs koala-net built (KOALA_NET_HELPER)"))
struct NetworkHelperRefusalTests {
    @Test func theRealHelpersRefusalIsQuotedEveryTime() async throws {
        let root = URL(fileURLWithPath: "/tmp/kn-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = try DedicatedNetworkSessionProvider(
            helper: URL(fileURLWithPath: refusalHelper!), diagnosticsRoot: root.appendingPathComponent("diagnostics"),
            confinement: NetworkHelperConfinement.verify, confineSpawn: false)
        for round in 0..<20 {
            let activation = NetworkActivation(
                vmId: "vm-n1", runId: "run-n1-\(round)", specGeneration: 1, routeRevision: 1,
                policyDigest: "sha256:" + String(repeating: "3", count: 64), internet: false,
                guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
                gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
                prohibitedPrefixes: ["10.0.0.0/8"], grants: [], aliases: [],
                quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2),
                domains: [NetworkDomain(name: "*.github.io", port: 443)])
            let opened = try await provider.openSession(activation)
            do {
                _ = try await provider.activate(opened.handle)
                Issue.record("round \(round): koala-net accepted a public-suffix grant")
            } catch let error as NetworkProviderError {
                guard case .helperFailed(let reason) = error else { Issue.record("\(error)"); continue }
                #expect(reason.hasPrefix("refused the activation: ") && reason.contains("is a public suffix"),
                        "round \(round): \(reason)")
            }
            try? await provider.closeSession(opened.handle)
        }
    }
}
