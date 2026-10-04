import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaJobs

// S01A2: inspect shows the host-service aliases derived from the spec.

private func view(_ allow: String) throws -> [String: Any] {
    let spec = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"box","mode":"environment","image":{"kind":"oci","reference":"alpine","platform":"linux/arm64"},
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
