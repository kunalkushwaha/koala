import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaNetwork

// S01A2: the spec-to-activation compiler.

private let routes = NetworkRouteSnapshot(
    routeRevision: 7, prohibitedPrefixes: ["192.168.1.0/24"],
    protectedPrefixes: ["192.168.127.0/24", "10.88.0.0/16"], hostPrefixes: ["192.168.1.5/32"])

private func network(_ allow: [VMNetworkGrant], internet: Bool = false) -> VMNetwork {
    VMNetwork(internet: internet, allow: allow, publish: [])
}

private func refusal(_ allow: [VMNetworkGrant]) -> NetworkPolicyError? {
    do { _ = try NetworkPolicyCompiler.compile(network(allow), routes: routes); return nil }
    catch let error as NetworkPolicyError { return error }
    catch { return NetworkPolicyError(pointer: "?", reason: "\(error)") }
}

@Test func grantsExpandIntoExactCanonicalHelperGrants() throws {
    let compiled = try NetworkPolicyCompiler.compile(network([
        .hostService(address: "127.0.0.1", protocolName: "tcp", ports: [8080, 8443]),
        .lan(cidr: "192.168.1.0/24", protocolName: "udp", ports: [5353]),
        .hostService(address: "192.168.1.5", protocolName: "tcp", ports: [22]),
        .hostService(address: "127.0.0.1", protocolName: "udp", ports: [53]),
    ]), routes: routes)
    #expect(compiled.grants == [
        NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 8080),
        NetworkGrant(protocolName: .tcp, address: "127.0.0.1", port: 8443),
        .lan(protocolName: .udp, cidr: "192.168.1.0/24", port: 5353),
        NetworkGrant(protocolName: .tcp, address: "192.168.1.5", port: 22),
        NetworkGrant(protocolName: .udp, address: "127.0.0.1", port: 53),
    ])
    // One alias per distinct host-service address, in order of first use.
    #expect(compiled.aliases == [
        NetworkAlias(name: "host-1.koala.internal", guestAddress: "198.19.0.1", finalAddress: "127.0.0.1"),
        NetworkAlias(name: "host-2.koala.internal", guestAddress: "198.19.0.2", finalAddress: "192.168.1.5"),
    ])
    #expect(compiled.aliasViews.first?.grants == ["tcp/8080", "tcp/8443", "udp/53"])
    let activation = compiled.activation(
        vmId: "vm-1", runId: "run-1", specGeneration: 3, routes: routes,
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2))
    #expect(activation.routeRevision == 7 && activation.policyDigest == compiled.digest && !activation.internet)
    #expect(activation.protectedPrefixes == routes.protectedPrefixes && activation.hostPrefixes == routes.hostPrefixes)
}

@Test func everyRefusalClassHasAPointer() {
    let cases: [([VMNetworkGrant], String)] = [
        ([.hostService(address: "host.example", protocolName: "tcp", ports: [80])], "/network/allow/0/address"),
        ([.hostService(address: "010.0.0.1", protocolName: "tcp", ports: [80])], "/network/allow/0/address"),
        ([.hostService(address: "::1", protocolName: "tcp", ports: [80])], "/network/allow/0/address"),
        ([.hostService(address: "1.2.3.4 ", protocolName: "tcp", ports: [80])], "/network/allow/0/address"),
        ([.hostService(address: "192.168.127.9", protocolName: "tcp", ports: [80])], "/network/allow/0/address"),
        ([.hostService(address: "169.254.169.254", protocolName: "tcp", ports: [80])], "/network/allow/0/address"),
        ([.hostService(address: "1.2.3.4", protocolName: "icmp", ports: [80])], "/network/allow/0/protocol"),
        ([.hostService(address: "1.2.3.4", protocolName: "tcp", ports: [0])], "/network/allow/0/ports"),
        ([.hostService(address: "1.2.3.4", protocolName: "tcp", ports: [80, 80])], "/network/allow/0/ports"),
        ([.lan(cidr: "192.168.1.9/24", protocolName: "tcp", ports: [22])], "/network/allow/0/cidr"),
        ([.lan(cidr: "192.168.1.0/024", protocolName: "tcp", ports: [22])], "/network/allow/0/cidr"),
        ([.lan(cidr: "10.0.0.0/7", protocolName: "tcp", ports: [22])], "/network/allow/0/cidr"),
        ([.lan(cidr: "10.0.0.0/8", protocolName: "tcp", ports: [22])], "/network/allow/0/cidr"),   // covers a pool
        ([.lan(cidr: "127.0.0.0/8", protocolName: "tcp", ports: [22])], "/network/allow/0/cidr"),
        ([.lan(cidr: "224.0.0.0/8", protocolName: "udp", ports: [22])], "/network/allow/0/cidr"),
        ([.hostService(address: "1.2.3.4", protocolName: "tcp", ports: [80]),
          .hostService(address: "1.2.3.4", protocolName: "tcp", ports: [80])], "/network/allow/1"),
        ([.lan(cidr: "192.168.1.0/24", protocolName: "tcp", ports: [22]),
          .lan(cidr: "192.168.1.128/25", protocolName: "tcp", ports: [22])], "/network/allow/1"),
        ([.hostService(address: "192.168.1.9", protocolName: "tcp", ports: [22]),
          .lan(cidr: "192.168.1.0/24", protocolName: "tcp", ports: [22])], "/network/allow/0"),
    ]
    for (allow, pointer) in cases {
        #expect(refusal(allow)?.pointer == pointer, "\(allow)")
    }
    // Different protocol or port is not ambiguous.
    #expect(refusal([.lan(cidr: "192.168.1.0/24", protocolName: "tcp", ports: [22]),
                     .lan(cidr: "192.168.1.128/25", protocolName: "udp", ports: [22])]) == nil)
}

@Test func aliasCapacityIsTheReservedRange() {
    let many = (1...255).map { VMNetworkGrant.hostService(address: "93.184.0.\($0)", protocolName: "tcp", ports: [443]) }
    #expect(refusal(Array(many.prefix(254))) == nil)
    #expect(refusal(many)?.pointer == "/network/allow")
}

@Test func digestIsDeterministicSensitiveToPolicyAndBlindToRoutes() throws {
    var random = SystemRandomNumberGenerator()
    var seen: [String: String] = [:]
    for _ in 0..<300 {
        let count = Int.random(in: 0...6, using: &random)
        var allow: [VMNetworkGrant] = []
        for index in 0..<count {
            if Bool.random(using: &random) {
                allow.append(.hostService(address: "93.184.\(index).\(Int.random(in: 1...254, using: &random))",
                                          protocolName: Bool.random() ? "tcp" : "udp", ports: [Int.random(in: 1...65535)]))
            } else {
                allow.append(.lan(cidr: "192.168.\(index + 10).0/24", protocolName: "tcp", ports: [22 + index]))
            }
        }
        let internet = Bool.random(using: &random)
        let spec = network(allow, internet: internet)
        let first = try NetworkPolicyCompiler.compile(spec, routes: routes)
        let otherRoutes = NetworkRouteSnapshot(routeRevision: 99, prohibitedPrefixes: [],
                                               protectedPrefixes: ["192.168.127.0/24"], hostPrefixes: [])
        let again = try NetworkPolicyCompiler.compile(spec, routes: otherRoutes)
        #expect(first.digest == again.digest, "route changes never change the policy digest")
        let key = "\(internet)|\(first.grants)|\(first.aliases)"
        if let previous = seen[first.digest] { #expect(previous == key, "digest collision") }
        seen[first.digest] = key
        let flipped = try NetworkPolicyCompiler.compile(network(allow, internet: !internet), routes: routes)
        #expect(flipped.digest != first.digest, "the internet flag is part of the digest")
    }
}

// S01B1: publication compiles in spec order and joins the digest only when
// present, so existing policies keep their digest.
@Test func publicationCompilesIntoTheActivationAndDigest() throws {
    let base = network([.hostService(address: "93.184.215.14", protocolName: "tcp", ports: [443])])
    let plain = try NetworkPolicyCompiler.compile(base, routes: routes)
    #expect(plain.publish.isEmpty)
    #expect(plain.digest == NetworkPolicyCompiler.digest(internet: false, grants: plain.grants, aliases: plain.aliases))
    let published = VMNetwork(internet: false, allow: base.allow, publish: [
        VMPublishedPort(protocol: "tcp", hostPort: 8080, guestPort: 80),
        VMPublishedPort(protocol: "udp", hostAddress: "0.0.0.0", scope: "lan", hostPort: 0, guestPort: 53),
    ])
    let compiled = try NetworkPolicyCompiler.compile(published, routes: routes)
    #expect(compiled.publish == [
        NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1", hostPort: 8080, guestPort: 80),
        NetworkPublishedPort(protocolName: .udp, scope: .lan, hostAddress: "0.0.0.0", hostPort: 0, guestPort: 53),
    ])
    #expect(compiled.digest != plain.digest)
    #expect(try NetworkPolicyCompiler.compile(published, routes: routes).digest == compiled.digest)
    let activation = compiled.activation(
        vmId: "vm", runId: "run", specGeneration: 1, routes: routes,
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2))
    #expect(activation.publish == compiled.publish)
    for (entries, pointer) in [
        ([VMPublishedPort(protocol: "tcp", hostAddress: "0.0.0.0", hostPort: 1, guestPort: 1)], "/network/publish/0/hostAddress"),
        ([VMPublishedPort(protocol: "tcp", hostAddress: "224.0.0.1", scope: "lan", hostPort: 1, guestPort: 1)], "/network/publish/0/hostAddress"),
        ([VMPublishedPort(protocol: "tcp", hostPort: 5, guestPort: 1),
          VMPublishedPort(protocol: "tcp", hostAddress: "0.0.0.0", scope: "lan", hostPort: 5, guestPort: 2)], "/network/publish/1"),
    ] {
        do {
            _ = try NetworkPolicyCompiler.compile(VMNetwork(internet: false, allow: [], publish: entries), routes: routes)
            Issue.record("\(entries) compiled")
        } catch let error as NetworkPolicyError {
            #expect(error.pointer == pointer)
        }
    }
}

// W19B: domain grants become the activation's `domains`.
@Test func domainGrantsBecomeActivationDomainsAndChangeTheDigest() throws {
    let plain = try NetworkPolicyCompiler.compile(network([]), routes: routes)
    let compiled = try NetworkPolicyCompiler.compile(network([
        .domain(name: "pypi.org", ports: [443, 80]), .domain(name: "*.example.com", ports: [443]),
    ]), routes: routes)
    #expect(compiled.domains == [NetworkDomain(name: "pypi.org", port: 443), NetworkDomain(name: "pypi.org", port: 80),
                                 NetworkDomain(name: "*.example.com", port: 443)])
    #expect(compiled.grants.isEmpty && compiled.aliases.isEmpty)
    #expect(compiled.digest != plain.digest)
    let reordered = try NetworkPolicyCompiler.compile(network([
        .domain(name: "*.example.com", ports: [443]), .domain(name: "pypi.org", ports: [80, 443]),
    ]), routes: routes)
    #expect(reordered.digest == compiled.digest, "the digest doesn't depend on order")

    let endpoint = NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee")
    let gateway = NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd")
    func activation(_ policy: CompiledNetworkPolicy) throws -> String {
        let value = policy.activation(vmId: "vm", runId: "run", specGeneration: 1, routes: routes, guest: endpoint,
                                      gateway: gateway, quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    #expect(try activation(compiled).contains(#""domains":[{"name":"pypi.org","port":443},{"name":"pypi.org","port":80},{"name":"*.example.com","port":443}]"#))
    #expect(try !activation(plain).contains("domains"), "omitted when there are none")
    // Without domains, the digest is what it was before W19B.
    #expect(plain.digest == NetworkPolicyCompiler.digest(internet: false, grants: [], aliases: []))

    // The parser's rules, again.
    #expect(throws: NetworkPolicyError.self) {
        try NetworkPolicyCompiler.compile(network([.domain(name: "pypi.org", ports: [443])], internet: true), routes: routes)
    }
    #expect(refusal([.domain(name: "PyPI.org", ports: [443])])?.pointer == "/network/allow/0/name")
    #expect(refusal([.domain(name: "pypi.org", ports: [443, 443])])?.pointer == "/network/allow/0/ports")
    #expect(refusal([.domain(name: "pypi.org", ports: [443]), .domain(name: "pypi.org", ports: [443])])?.pointer
            == "/network/allow/1")
}
