import Foundation
import KoalaSystem
import KoalaConfiguration
import Testing
@testable import KoalaJobs

// S01A2: inspect shows the host-service aliases derived from the spec.

private func view(_ allow: String) throws -> [String: Any] {
    let spec = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"box","mode":"environment","image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
     "network":{"internet":false,"allow":\(allow),"publish":[]}}
    """.utf8)).canonicalData
    let detail = VMDetailView(id: "vm-1", name: "box", mode: "environment", observedState: "Stopped",
                              specGeneration: 1, currentRunId: nil, cleanupPolicy: "retain", spec: spec,
                              etag: "\"k1.x\"")
    return try #require(try JSONSerialization.jsonObject(with: detail.json()) as? [String: Any])
}

@Test func inspectShowsDeterministicHostServiceAliases() throws {
    let object = try view("""
    [{"kind":"host-service","address":"127.0.0.1","protocol":"tcp","ports":[8080]},
     {"kind":"lan","cidr":"192.168.1.0/24","protocol":"udp","ports":[5353]},
     {"kind":"host-service","address":"127.0.0.1","protocol":"udp","ports":[53]}]
    """)
    let network = try #require(object["network"] as? [String: Any])
    let aliases = try #require(network["aliases"] as? [[String: Any]])
    #expect(aliases.count == 1)
    #expect(aliases.first?["name"] as? String == "host-1.koala.internal")
    #expect(aliases.first?["guestAddress"] as? String == "198.19.0.1")
    #expect(aliases.first?["finalAddress"] as? String == "127.0.0.1")
    #expect(aliases.first?["grants"] as? [String] == ["tcp/8080", "udp/53"])
    #expect(network["policyError"] == nil)
}

@Test func inspectReportsAPolicyTheCompilerRefuses() throws {
    let object = try view("""
    [{"kind":"lan","cidr":"192.168.1.9/24","protocol":"tcp","ports":[22]}]
    """)
    let network = try #require(object["network"] as? [String: Any])
    let error = try #require(network["policyError"] as? [String: String])
    #expect(error["pointer"] == "/network/allow/0/cidr" && (network["aliases"] as? [Any])?.isEmpty == true)
}

// #485 N4: a stored spec today's parser refuses, such as one made before W19B
// F1 with a public-suffix grant, reports that refusal rather than an empty
// network.
@Test func inspectReportsAStoredSpecTheParserNowRefuses() throws {
    let stored = Data("""
    {"name":"box","mode":"environment","image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
     "network":{"internet":false,"allow":[{"kind":"domain","name":"*.co.uk","ports":[443]}],"publish":[]}}
    """.utf8)
    #expect(throws: ConfigurationError.self) { try ConfigurationParser.validateVMSpec(stored) }
    let detail = VMDetailView(id: "vm-1", name: "box", mode: "environment", observedState: "Stopped",
                              specGeneration: 1, currentRunId: nil, cleanupPolicy: "retain", spec: stored,
                              etag: "\"k1.x\"")
    let object = try #require(try JSONSerialization.jsonObject(with: detail.json()) as? [String: Any])
    let network = try #require(object["network"] as? [String: Any])
    let error = try #require(network["policyError"] as? [String: String])
    #expect(error["pointer"] == "/network/allow/0/name", "\(error)")
    #expect(error["reason"]?.contains("public suffix") == true, "\(error)")
    #expect((network["aliases"] as? [Any])?.isEmpty == true)
}

// S01B2B: published listeners appear only while the session is attached.
private func attachedView(attached: Bool) throws -> [String: Any] {
    let spec = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"box","mode":"environment","image":{"kind":"oci","reference":"alpine","platform":"\(HostPlatform.guest)"},
     "network":{"internet":false,"allow":[],"publish":[{"protocol":"tcp","scope":"loopback","hostPort":0,"guestPort":8080}]}}
    """.utf8)).canonicalData
    var detail = VMDetailView(id: "vm-1", name: "box", mode: "environment", observedState: "Running",
                              specGeneration: 1, currentRunId: "run-1", cleanupPolicy: "retain", spec: spec,
                              etag: "\"k1.x\"")
    detail.attached = attached
    detail.publishedJSON = """
    [{"guestPort":8080,"hostAddress":"127.0.0.1","hostPort":54321,"protocol":"tcp","scope":"loopback"}]
    """
    let object = try #require(try JSONSerialization.jsonObject(with: detail.json()) as? [String: Any])
    return try #require(object["network"] as? [String: Any])
}

@Test func inspectShowsActualListenersOnlyWhileAttached() throws {
    let live = try attachedView(attached: true)
    #expect(live["attached"] as? Bool == true)
    let published = try #require(live["published"] as? [[String: Any]])
    #expect(published.count == 1)
    #expect(published.first?["hostPort"] as? Int == 54321, "the kernel-chosen port, not the requested 0")
    #expect(published.first?["hostAddress"] as? String == "127.0.0.1")
    let lost = try attachedView(attached: false)
    #expect(lost["attached"] as? Bool == false)
    #expect((lost["published"] as? [Any])?.isEmpty == true, "a closed session publishes nothing")
}

// B01A2a: broker grants appear under network.brokers, only when present.
@Test func inspectShowsBrokerGrants() throws {
    let object = try view("""
    [{"kind":"host-service","address":"127.0.0.1","protocol":"tcp","ports":[8080]},
     {"kind":"broker","name":"anthropic","policy":"anthropic-main","limits":{"concurrency":2}}]
    """)
    let network = try #require(object["network"] as? [String: Any])
    let brokers = try #require(network["brokers"] as? [[String: Any]])
    #expect(brokers.count == 1)
    #expect(brokers.first?["name"] as? String == "anthropic.broker.koala.internal")
    #expect(brokers.first?["guestAddress"] as? String == "198.19.0.2")
    #expect(brokers.first?["port"] as? Int == 80)
    #expect(brokers.first?["policy"] as? String == "anthropic-main")
    #expect(brokers.first?["limits"] as? [String: Int] == ["concurrency": 2])
    let plain = try #require(try view("[]")["network"] as? [String: Any])
    #expect(plain["brokers"] == nil)
}
