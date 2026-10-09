import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaNetwork

// B01A2a: broker grants in the compiler, the digest and the activation.

private let routes = NetworkRouteSnapshot(routeRevision: 1, prohibitedPrefixes: [],
                                          protectedPrefixes: ["192.168.127.0/24"], hostPrefixes: [])

@Test func brokerAliasesFollowHostAliasesInThePool() throws {
    let compiled = try NetworkPolicyCompiler.compile(VMNetwork(internet: false, allow: [
        .broker(name: "Anthropic", policy: "anthropic-main", limits: ["concurrency": 2]),
        .hostService(address: "127.0.0.1", protocolName: "tcp", ports: [8080]),
        .broker(name: "openai", policy: "openai-main", limits: [:]),
    ], publish: []), routes: routes)
    #expect(compiled.aliases.map(\.guestAddress) == ["198.19.0.1"])
    #expect(compiled.brokers.map(\.guestAddress) == ["198.19.0.2", "198.19.0.3"])
    #expect(compiled.brokers.map(\.dnsName) == ["anthropic.broker.koala.internal", "openai.broker.koala.internal"])
    #expect(compiled.brokers[0].limits == ["concurrency": 2])
    #expect(compiled.grants.count == 1)  // broker grants are not dialed grants

    let activation = compiled.activation(
        vmId: "vm-1", runId: "run-1", specGeneration: 1, routes: routes,
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2))
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(activation)) as? [String: Any])
    #expect((object["descriptors"] as? [String: Int]) == ["packet-socket": 3, "network-lifecycle": 4, "broker-channel": 5])
    let brokers = try #require(object["brokers"] as? [[String: String]])
    #expect(brokers == [["name": "Anthropic", "guestAddress": "198.19.0.2"], ["name": "openai", "guestAddress": "198.19.0.3"]])
}

@Test func noBrokersLeavesActivationAndDigestUnchanged() throws {
    let plain = VMNetwork(internet: true, allow: [.hostService(address: "127.0.0.1", protocolName: "tcp", ports: [80])],
                          publish: [])
    let compiled = try NetworkPolicyCompiler.compile(plain, routes: routes)
    // The digest of a policy without brokers is computed exactly as before.
    #expect(compiled.digest == NetworkPolicyCompiler.digest(internet: true, grants: compiled.grants, aliases: compiled.aliases))
    let activation = compiled.activation(
        vmId: "vm-1", runId: "run-1", specGeneration: 1, routes: routes,
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2))
    let text = String(decoding: try JSONEncoder().encode(activation), as: UTF8.self)
    #expect(!text.contains("broker"))
    // Adding a broker grant changes the digest.
    var withBroker = plain
    withBroker = VMNetwork(internet: true, allow: plain.allow + [.broker(name: "x", policy: "p", limits: [:])], publish: [])
    #expect(try NetworkPolicyCompiler.compile(withBroker, routes: routes).digest != compiled.digest)
    // So does changing its policy or limits.
    let a = try NetworkPolicyCompiler.compile(VMNetwork(internet: true, allow: [.broker(name: "x", policy: "p", limits: [:])], publish: []), routes: routes)
    let b = try NetworkPolicyCompiler.compile(VMNetwork(internet: true, allow: [.broker(name: "x", policy: "q", limits: [:])], publish: []), routes: routes)
    let c = try NetworkPolicyCompiler.compile(VMNetwork(internet: true, allow: [.broker(name: "x", policy: "p", limits: ["concurrency": 1])], publish: []), routes: routes)
    #expect(Set([a.digest, b.digest, c.digest]).count == 3)
}

@Test func compilerRefusesDuplicateBrokerNames() {
    #expect(throws: NetworkPolicyError.self) {
        _ = try NetworkPolicyCompiler.compile(VMNetwork(internet: false, allow: [
            .broker(name: "x", policy: "p", limits: [:]), .broker(name: "X", policy: "q", limits: [:]),
        ], publish: []), routes: routes)
    }
}
