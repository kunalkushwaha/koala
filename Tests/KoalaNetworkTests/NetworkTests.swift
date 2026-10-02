import Foundation
import Testing
@testable import KoalaNetwork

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
        activeFlows: 1, openedFlows: 2, closedFlows: 1, denialEvents: 4, failure: nil)
    #expect(try JSONDecoder().decode(
        NetworkSessionObservation.self, from: JSONEncoder().encode(observation)) == observation)
}
