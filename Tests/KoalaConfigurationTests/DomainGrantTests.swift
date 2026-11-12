import Foundation
import KoalaSystem
import KoalaConfiguration
import Testing

// W19B: the `domain` network grant kind.

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func spec(internet: Bool, allow: [[String: Any]]) throws -> Data {
    var data = try Data(contentsOf: root.appendingPathComponent("docs/contracts/fixtures/configuration/valid/vm.json"))
    if HostPlatform.guest != "linux/arm64" {
        data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "linux/arm64", with: HostPlatform.guest).utf8)
    }
    let wrapper = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let document = try #require(wrapper["instance"] as? [String: Any])
    var vmSpec = try #require(document["spec"] as? [String: Any])
    var network = try #require(vmSpec["network"] as? [String: Any])
    network["internet"] = internet
    network["allow"] = allow
    vmSpec["network"] = network
    return try JSONSerialization.data(withJSONObject: vmSpec, options: [.sortedKeys])
}

private func refusal(internet: Bool = false, _ allow: [[String: Any]]) -> ConfigurationError? {
    do { _ = try ConfigurationParser.validateVMSpec(try spec(internet: internet, allow: allow)); return nil }
    catch let error as ConfigurationError { return error }
    catch { return ConfigurationError(code: "?", pointer: "?", message: "\(error)") }
}

@Test func domainGrantsDecodeAndRoundTrip() throws {
    let validated = try ConfigurationParser.validateVMSpec(try spec(internet: false, allow: [
        ["kind": "domain", "name": "pypi.org", "ports": [443]],
        ["kind": "domain", "name": "*.pythonhosted.org", "ports": [80, 443]],
        ["kind": "broker", "name": "openai", "policy": "openai-main"],
    ]))
    let allow = validated.spec.network.allow
    #expect(allow.first == .domain(name: "pypi.org", ports: [443]))
    #expect(allow.dropFirst().first == .domain(name: "*.pythonhosted.org", ports: [80, 443]))
    let encoded = try JSONEncoder().encode(allow)
    #expect(try JSONDecoder().decode([VMNetworkGrant].self, from: encoded) == allow)
    #expect(String(decoding: encoded, as: UTF8.self).contains(#""kind":"domain""#))
}

@Test func domainGrantsNeedTheInternetOffAndCanonicalNames() {
    let withInternet = refusal(internet: true, [["kind": "domain", "name": "pypi.org", "ports": [443]]])
    #expect(withInternet?.pointer == "/network/allow/0" && withInternet?.message == "A domain grant needs \"internet\": false.")
    let long = String(repeating: "a", count: 63)
    for (name, bad) in [("PyPI.org", true), ("pypi.org.", true), ("localhost", true), ("*.com", true),
                        ("a.*.com", true), ("1.2.3.4", true), ("py_pi.org", true), ("-a.org", true),
                        (long + "a.org", true), ("bücher.de", true), ("", true), ("x." + long + ".org", false),
                        ("*.co.uk", true), ("*.example.co.uk", false), ("a-1.b2.io", false)] {
        let error = refusal([["kind": "domain", "name": name, "ports": [443]]])
        if bad {
            #expect(error?.pointer.hasPrefix("/network/allow/0/name") == true, "\(name): \(String(describing: error))")
        } else {
            #expect(error == nil, "\(name): \(String(describing: error))")
        }
    }
    #expect(refusal([["kind": "domain", "name": "pypi.org", "ports": [443]],
                     ["kind": "domain", "name": "pypi.org", "ports": [80]]])?.pointer == "/network/allow/1/name")
    #expect(refusal([["kind": "domain", "name": "pypi.org", "ports": [443, 443]]])?.pointer == "/network/allow/0/ports/1")
    #expect(refusal([["kind": "domain", "name": "pypi.org", "ports": []]])?.pointer.hasPrefix("/network/allow/0/ports") == true)
    #expect(refusal([["kind": "domain", "name": "pypi.org", "ports": [0]]])?.pointer == "/network/allow/0/ports/0")
    #expect(refusal([["kind": "domain", "name": "pypi.org", "ports": [443], "protocol": "tcp"]]) != nil,
            "no protocol field: domain grants are TCP")
    // At most 256 name-and-port pairs (koala-net's bound), and 64 grants.
    let fiveHundred = (0..<5).map { index -> [String: Any] in
        ["kind": "domain", "name": "h\(index).example.com", "ports": Array(1...60)]
    }
    #expect(refusal(fiveHundred)?.pointer == "/network/allow/4/ports")
    let sixtyFive = (0..<65).map { ["kind": "domain", "name": "h\($0).example.com", "ports": [443]] as [String: Any] }
    #expect(refusal(sixtyFive)?.pointer == "/network/allow/64")
}

// W19B F1: koala-net's public-suffix rule (W19A F4), in the parser, so a
// spec with one is refused before anything is created.
@Test func publicSuffixGrantsAreRefusedWithThePointer() {
    for (name, why) in [("*.co.uk", "is a public suffix"), ("co.uk", "is a public suffix"),
                        ("*.github.io", "is a public suffix"), ("*.githubusercontent.com", "is a public suffix"),
                        ("*.amazonaws.com", "covers a public suffix"), ("*.xn--55qx5d.cn", "is a public suffix")] {
        let error = refusal([["kind": "domain", "name": name, "ports": [443]]])
        #expect(error?.pointer == "/network/allow/0/name", "\(name)")
        #expect(error?.message == "A domain grant can't be or cover a public suffix (\(name) \(why)); grant a host under it.",
                "\(name): \(String(describing: error?.message))")
    }
    for name in ["user.github.io", "*.pypi.org", "bucket.s3.amazonaws.com"] {
        #expect(refusal([["kind": "domain", "name": name, "ports": [443]]]) == nil, "\(name)")
    }
}
