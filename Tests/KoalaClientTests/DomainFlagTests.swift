import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaClient

// W19B: `koala create --domain NAME[:PORTS]`, the plan and inspect lines.

private func parse(_ words: [String]) throws -> ParsedCommand { try CLIArguments.parse(words) }

private func refusal(_ words: [String]) -> String? {
    do { _ = try parse(words); return nil } catch let error as CLIUsageError {
        if case .invalid(let message) = error { return message }
        return "\(error)"
    } catch { return "\(error)" }
}

@Test func domainFlagsBuildDomainGrants() throws {
    let command = try parse(["create", "dev", "--image", "alpine", "--no-internet", "--domain", "PyPI.org.",
                             "--domain", "*.example.com:80,443", "--broker", "ai=openai-main"])
    #expect(command.domains == ["PyPI.org.", "*.example.com:80,443"])
    let spec = try FlagSpec.make(command)
    let network = try #require(spec["network"] as? [String: Any])
    #expect(network["internet"] as? Bool == false)
    let allow = try #require(network["allow"] as? [[String: Any]])
    #expect(allow.count == 3)
    #expect(allow[1]["kind"] as? String == "domain" && allow[1]["name"] as? String == "pypi.org"
            && allow[1]["ports"] as? [Int] == [443])
    #expect(allow[2]["name"] as? String == "*.example.com" && allow[2]["ports"] as? [Int] == [80, 443])
    #expect(FlagSpec.authorityLines(spec) == [
        "internet off", "broker ai -> policy openai-main", "domain pypi.org:443/tcp", "domain *.example.com:80,443/tcp",
    ])
    // The built spec validates against the real parser.
    let validated = try ConfigurationParser.validateVMSpec(try JSONSerialization.data(withJSONObject: spec))
    #expect(validated.spec.network.allow.contains(.domain(name: "*.example.com", ports: [80, 443])))
}

@Test func domainFlagMisuseIsRefused() {
    let usage = "--domain takes NAME[:PORT[,PORT...]], a host name such as pypi.org or *.example.com, ports 1-65535"
    #expect(refusal(["create", "x", "--image", "a", "--domain", "pypi.org"])
            == "--domain needs --no-internet: a domain grant lets a VM without the internet reach a host")
    for bad in ["localhost", "*.com", "1.2.3.4", "pypi.org:0", "pypi.org:70000", "pypi.org:", "pypi.org:443,443",
                "pypi.org:x", "py pi.org", "*", "a.*.com"] {
        #expect(refusal(["create", "x", "--image", "a", "--no-internet", "--domain", bad]) == usage, "\(bad)")
    }
    #expect(refusal(["create", "x", "--template", "t", "--domain", "pypi.org"])?.hasPrefix("with --template, only") == true)
    #expect(refusal(["create", "-f", "vm.json", "--domain", "pypi.org"])
            == "process, network and secret flags apply to flag-based creation, not -f FILE")
    #expect(refusal(["run", "--image", "a", "--domain", "pypi.org", "--", "true"])
            == "--entrypoint, --no-internet, --broker, --host-service, --domain, --secret-env and --secret-file apply to create")
}

@Test func inspectShowsDomainGrants() {
    #expect(InspectRenderer.grant(["kind": "domain", "name": "pypi.org", "ports": [443]]) == "domain pypi.org:443/tcp")
    #expect(InspectRenderer.grant(["kind": "domain", "name": "*.example.com", "ports": [80, 443]])
            == "domain *.example.com:80,443/tcp")
    // A name from a stored spec is escaped when the details view prints it.
    let shown = InspectRenderer.labeled(title: "vm", [("grants", [InspectRenderer.grant(
        ["kind": "domain", "name": "a\u{1b}[31m.org", "ports": [443]])])])
    #expect(!shown.joined().contains("\u{1b}"))
}

// W19B F1: --domain refuses a public suffix in one line, before anything is created.
@Test func domainFlagRefusesAPublicSuffix() {
    // #485 N3: the example host is under the refused suffix, and is itself a grant --domain takes.
    for (name, why, example) in [("*.co.uk", "is a public suffix", "www.example.co.uk"),
                                 ("co.uk", "is a public suffix", "www.example.co.uk"),
                                 ("*.github.io", "is a public suffix", "www.example.github.io"),
                                 ("*.amazonaws.com", "covers a public suffix", "www.example.amazonaws.com"),
                                 ("*.CO.UK.", "is a public suffix", "www.example.co.uk")] {
        let shown = name.lowercased().hasSuffix(".") ? String(name.lowercased().dropLast()) : name.lowercased()
        #expect(refusal(["create", "x", "--image", "a", "--no-internet", "--domain", name])
                == "--domain \(shown) \(why); grant a host under it (\(example), say); nothing was changed",
                "\(name)")
        #expect(refusal(["create", "x", "--image", "a", "--no-internet", "--domain", example]) == nil, "\(example)")
    }
    for name in ["user.github.io", "*.pypi.org", "bucket.s3.amazonaws.com:443"] {
        #expect(refusal(["create", "x", "--image", "a", "--no-internet", "--domain", name]) == nil, "\(name)")
    }
}
