import Foundation
import KoalaSystem
import KoalaConfiguration
import Testing

/// L06G1: the contract fixtures are written for linux/arm64. This host reads
/// them with its own guest platform (unchanged on an ARM64 host).
private func hostData(contentsOf url: URL) throws -> Data {
    let data = try Data(contentsOf: url)
    guard HostPlatform.guest != "linux/arm64" else { return data }
    return Data(String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "linux/arm64", with: HostPlatform.guest).utf8)
}

// B01A2a: the `broker` network grant kind.

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func spec(allow: [[String: Any]]) throws -> Data {
    let data = try hostData(contentsOf: root.appendingPathComponent("docs/contracts/fixtures/configuration/valid/vm.json"))
    let wrapper = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let document = try #require(wrapper["instance"] as? [String: Any])
    var vmSpec = try #require(document["spec"] as? [String: Any])
    var network = try #require(vmSpec["network"] as? [String: Any])
    network["allow"] = allow
    vmSpec["network"] = network
    return try JSONSerialization.data(withJSONObject: vmSpec, options: [.sortedKeys])
}

private func pointer(_ allow: [[String: Any]]) -> String? {
    do { _ = try ConfigurationParser.validateVMSpec(try spec(allow: allow)); return nil }
    catch let error as ConfigurationError { return error.pointer }
    catch { return "?" }
}

@Test func brokerGrantDecodesAndRoundTrips() throws {
    let validated = try ConfigurationParser.validateVMSpec(try spec(allow: [
        ["kind": "broker", "name": "anthropic", "policy": "anthropic-main", "limits": ["requestsPerMinute": 30]],
        ["kind": "broker", "name": "openai", "policy": "openai-main"],
        ["kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [8080]],
    ]))
    #expect(validated.spec.network.allow == [
        .broker(name: "anthropic", policy: "anthropic-main", limits: ["requestsPerMinute": 30]),
        .broker(name: "openai", policy: "openai-main", limits: [:]),
        .hostService(address: "127.0.0.1", protocolName: "tcp", ports: [8080]),
    ])
    // Canonical JSON omits empty limits and re-validates to the same spec.
    let again = try ConfigurationParser.validateVMSpec(validated.canonicalData)
    #expect(again.spec == validated.spec)
    let text = String(decoding: validated.canonicalData, as: UTF8.self)
    #expect(text.contains(#""kind":"broker""#) && !text.contains(#""name":"openai","policy":"openai-main","limits""#))
}

@Test func brokerGrantRefusesBadFields() {
    #expect(pointer([["kind": "broker", "name": "x", "policy": "p", "protocol": "tcp"]]) == "/network/allow/0/protocol")
    #expect(pointer([["kind": "broker", "name": "-bad", "policy": "p"]]) == "/network/allow/0/name")
    #expect(pointer([["kind": "broker", "name": "a/b", "policy": "p"]]) == "/network/allow/0/name")
    #expect(pointer([["kind": "broker", "name": "x", "policy": "../p"]]) == "/network/allow/0/policy")
    #expect(pointer([["kind": "broker", "name": "x"]]) == "/network/allow/0/policy")
    #expect(pointer([["kind": "broker", "name": "x", "policy": "p", "limits": ["burst": 1]]])
        == "/network/allow/0/limits/burst")
    #expect(pointer([["kind": "broker", "name": "x", "policy": "p", "limits": ["concurrency": 0]]])
        == "/network/allow/0/limits/concurrency")
    #expect(pointer([["kind": "broker", "name": "x", "policy": "p"], ["kind": "broker", "name": "X", "policy": "q"]])
        == "/network/allow/1/name")
    let nine = (0..<9).map { ["kind": "broker", "name": "b\($0)", "policy": "p"] as [String: Any] }
    #expect(pointer(nine) == "/network/allow/8")
}

// The schema fixture and the Swift parser agree on the broker grant shape.
@Test func brokerFixtureParsesInSwift() throws {
    let data = try hostData(contentsOf: root.appendingPathComponent("docs/contracts/fixtures/configuration/valid/vm-broker.json"))
    let wrapper = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let instance = try JSONSerialization.data(withJSONObject: try #require(wrapper["instance"]), options: [.sortedKeys])
    let parsed = try ConfigurationParser.validate(instance)
    guard case .virtualMachine(let file) = parsed.document else { Issue.record("not a VM file"); return }
    #expect(file.spec.network.allow.count == 2)
    #expect(file.spec.network.allow.first == .broker(name: "anthropic", policy: "anthropic-main",
                                                      limits: ["requestsPerMinute": 30, "concurrency": 2]))
}
