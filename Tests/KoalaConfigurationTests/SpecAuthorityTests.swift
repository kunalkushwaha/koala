import Foundation
import KoalaConfiguration
import Testing

// W08D2: the authority digest covers network, shares, volumes and secrets.

private func digest(_ spec: [String: Any]) throws -> String {
    try SpecAuthority.digest(canonicalSpec: JSONSerialization.data(withJSONObject: ["spec": spec]))
}

@Test func authorityDigestFollowsGrantsOnly() throws {
    let base: [String: Any] = [
        "name": "box", "mode": "environment", "resources": ["vcpus": 1, "memoryMiB": 512, "diskMiB": 1024],
        "network": ["internet": false, "allow": [], "publish": []], "shares": [], "volumes": [], "secrets": [],
    ]
    let first = try digest(base)
    #expect(first.hasPrefix("sha256:") && first.count == 71)
    // Key order in the document doesn't matter; the bare spec gives the same digest.
    #expect(try SpecAuthority.digest(canonicalSpec: JSONSerialization.data(withJSONObject: base)) == first)
    var resources = base; resources["resources"] = ["vcpus": 2, "memoryMiB": 1024, "diskMiB": 2048]
    resources["labels"] = ["team": "x"]; resources["process"] = ["arguments": ["/bin/sh"]]
    #expect(try digest(resources) == first, "resources, labels and the process are not authority")
    var internet = base; internet["network"] = ["internet": true, "allow": [], "publish": []]
    var port = base
    port["network"] = ["internet": false, "allow": [],
                       "publish": [["hostAddress": "127.0.0.1", "hostPort": 8080, "guestPort": 80, "protocol": "tcp"]]]
    var limits = base
    limits["network"] = ["internet": false, "publish": [],
                         "allow": [["kind": "broker", "name": "m", "policy": "p", "limits": ["concurrency": 2]]]]
    var limits2 = limits
    limits2["network"] = ["internet": false, "publish": [],
                          "allow": [["kind": "broker", "name": "m", "policy": "p", "limits": ["concurrency": 4]]]]
    var share = base; share["shares"] = [["source": "/Users/x/src", "destination": "/src", "readOnly": true]]
    var share2 = base; share2["shares"] = [["source": "/Users/x/src", "destination": "/src", "readOnly": false]]
    var secret = base; secret["secrets"] = [["name": "token", "variable": "TOKEN"]]
    var absent = base; absent.removeValue(forKey: "volumes")
    let all = try [first, digest(internet), digest(port), digest(limits), digest(limits2), digest(share),
                   digest(share2), digest(secret), digest(absent)]
    #expect(Set(all).count == all.count, "each grant change gives a new digest")
    #expect(throws: ConfigurationError.self) { _ = try SpecAuthority.digest(canonicalSpec: Data("[]".utf8)) }
}
