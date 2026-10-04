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
        aliases: [], quotas: NetworkQuotas(maxFlows: 256, maxPendingDials: 32))
    let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    #expect(Set(encoded.keys) == Set(expected.keys))
    #expect(NSDictionary(dictionary: encoded).isEqual(to: expected), "\(encoded)")
}
