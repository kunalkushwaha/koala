import Foundation
import Testing
@testable import KoalaClient
@testable import KoalaConfiguration

// W14: `koala create NAME --template T`, `--set`, and `koala template`.

private func parse(_ words: [String]) throws -> ParsedCommand { try CLIArguments.parse(words) }

@Test func createTakesATemplateItsParametersAndResources() throws {
    let command = try parse(["create", "hermes", "--template", "hermes", "--set", "model=gpt-4.1", "--set", "port=9000",
                             "--cpus", "4", "--memory", "4096", "--yes", "--value-stdin", "--timeout", "1800", "--wait"])
    #expect(command.verb == "create" && command.arguments == ["hermes"] && command.template == "hermes")
    #expect(command.settings == [.init(name: "model", value: "gpt-4.1"), .init(name: "port", value: "9000")])
    #expect(command.cpus == 4 && command.memoryMiB == 4096 && command.yes && command.valueStdin && command.timeoutSeconds == 1800)
    // A value keeps everything after the first '=', and may be empty.
    #expect(try parse(["create", "x", "--template", "./t.json", "--set", "a=b=c", "--set", "tls-pin="]).settings
            == [.init(name: "a", value: "b=c"), .init(name: "tls-pin", value: "")])
    // The other ways to create are unchanged.
    #expect(try parse(["create", "x", "--image", "alpine"]).template == nil)
    #expect(try parse(["create", "-f", "vm.json"]).file == "vm.json")
}

@Test func templateMisuseFailsBeforeAnythingIsSent() {
    for bad in [
        ["create", "x", "--template", "t", "--image", "alpine"],
        ["create", "x", "--template", "t", "--catalog", "ubuntu"],
        ["create", "x", "--template", "t", "-f", "vm.json"],
        ["create", "--template", "t"],
        ["create", "x", "y", "--template", "t"],
        ["create", "x", "--template", "t", "--", "gateway", "run"],
        ["create", "x", "--template", "t", "--json"],
        ["create", "x", "--template", "t", "--publish", "8642:8642"],
        ["create", "x", "--template", "t", "--volume", "data:/data"],
        ["create", "x", "--template", "t", "--mount", "/tmp:/tmp"],
        ["create", "x", "--template", "t", "--broker", "a=b"],
        ["create", "x", "--template", "t", "--host-service", "127.0.0.1:5432"],
        ["create", "x", "--template", "t", "--secret-env", "a=B"],
        ["create", "x", "--template", "t", "--secret-file", "a=/b"],
        ["create", "x", "--template", "t", "--env", "A=B"],
        ["create", "x", "--template", "t", "--user", "root"],
        ["create", "x", "--template", "t", "--workdir", "/w"],
        ["create", "x", "--template", "t", "--entrypoint", "/bin/sh"],
        ["create", "x", "--template", "t", "--mode", "service"],
        ["create", "x", "--template", "t", "--profile", "lean"],
        ["create", "x", "--template", "t", "--set", "no-equals"],
        ["create", "x", "--template", "t", "--set", "=value"],
        ["create", "x", "--template", "t", "--model", "m"],
        ["create", "x", "--image", "alpine", "--set", "k=v"],
        ["create", "x", "--image", "alpine", "--yes"],
        ["create", "x", "--image", "alpine", "--value-stdin"],
        ["policy", "create", "p", "--template", "openai", "--set", "k=v"],
        ["run", "--image", "alpine", "--template", "t", "--", "true"],
        ["template", "list", "extra"],
        ["template", "inspect"],
        ["template", "inspect", "a", "b"],
        ["template", "inspect", "hermes", "--yes"],
        ["template", "inspect", "hermes", "--value-stdin"],
        // W16
        ["policy", "templates", "a", "b"],
        // W15
        ["template", "update", "extra"],
        ["template", "update", "--source"],
        ["template", "update", "--yes"],
        ["template", "update", "--set", "k=v"],
        ["template", "list", "--source", "file:///tmp/t"],
        ["template", "inspect", "hermes", "--source", "file:///tmp/t"],
        ["create", "x", "--template", "t", "--source", "file:///tmp/t"],
        ["policy", "templates", "--source", "file:///tmp/t"],
    ] {
        #expect(throws: CLIUsageError.self, "\(bad)") { try parse(bad) }
    }
}

// W14B: --internet and --no-internet override a template's choice, and only there.
@Test func createTemplateTakesAnInternetOverride() throws {
    let on = try parse(["create", "hermes", "--template", "hermes", "--internet", "--yes"])
    #expect(on.verb == "create" && on.template == "hermes" && on.internet && !on.noInternet && on.yes)
    let off = try parse(["create", "hermes", "--template", "./t.json", "--no-internet"])
    #expect(off.template == "./t.json" && off.noInternet && !off.internet)
    let neither = try parse(["create", "hermes", "--template", "hermes"])
    #expect(!neither.internet && !neither.noInternet)
    // Flag-based creation keeps --no-internet.
    #expect(try parse(["create", "x", "--image", "alpine", "--no-internet"]).noInternet)

    func refusal(_ words: [String]) -> String? {
        do { _ = try parse(words); return nil } catch let error as CLIUsageError {
            if case .invalid(let message) = error { return message }
            return "\(error)"
        } catch { return "\(error)" }
    }
    #expect(refusal(["create", "x", "--template", "t", "--internet", "--no-internet"])
            == "--internet and --no-internet exclude each other")
    #expect(refusal(["create", "x", "--template", "t", "--no-internet", "--internet"])
            == "--internet and --no-internet exclude each other")
    #expect(refusal(["create", "x", "--image", "alpine", "--internet"])
            == "--internet applies to create --template; other VMs have the internet unless --no-internet")
    #expect(refusal(["create", "x", "--catalog", "ubuntu-24.04", "--internet"])
            == "--internet applies to create --template; other VMs have the internet unless --no-internet")
    #expect(refusal(["create", "-f", "vm.json", "--internet"])
            == "--internet applies to create --template; other VMs have the internet unless --no-internet")
    #expect(refusal(["create", "-f", "vm.json", "--no-internet"])
            == "process, network and secret flags apply to flag-based creation, not -f FILE")
    for verb in [["run", "--image", "alpine", "--internet", "--", "true"], ["start", "x", "--internet"],
                 ["edit", "x", "--internet"], ["template", "inspect", "hermes", "--internet"]] {
        #expect(refusal(verb) == "--internet applies to create --template", "\(verb)")
    }
    #expect(refusal(["template", "inspect", "hermes", "--no-internet"])
            == "--entrypoint, --no-internet, --broker, --host-service, --domain, --secret-env and --secret-file apply to create")
    // The other flags are still refused with --template, and the message names the new ones.
    #expect(refusal(["create", "x", "--template", "t", "--broker", "a=b"])
            == "with --template, only --set, --cpus, --memory, --disk, --internet, --no-internet, --value-stdin, "
            + "--yes and --timeout apply")
}

@Test func templateCommandsParse() throws {
    #expect(try parse(["template", "list"]).verb == "template-list")
    #expect(try parse(["template", "ls", "--json"]).verb == "template-list")
    let inspect = try parse(["template", "inspect", "./agent.json", "--set", "port=1", "--json"])
    #expect(inspect.verb == "template-inspect" && inspect.arguments == ["./agent.json"] && inspect.json
            && inspect.settings == [.init(name: "port", value: "1")])
    // W16
    #expect(try parse(["policy", "templates", "openai", "--json"]).arguments == ["openai"])
    #expect(try parse(["policy", "templates"]).arguments.isEmpty)
    // W15
    let update = try parse(["template", "update"])
    #expect(update.verb == "template-update" && update.arguments.isEmpty && update.source == nil)
    let mirror = try parse(["template", "update", "--source", "https://example.com/tap/", "--json"])
    #expect(mirror.source == "https://example.com/tap/" && mirror.json)
}

@Test func templateVolumeSizesFollowVolumeCreate() {
    for text in ["2GiB", "2gib", "128MiB", "128", "127", "1024GiB", "1025GiB", "0", "-1GiB", " 2GiB", "2 GiB",
                 "2TB", "", "GiB", "99999999999999999999GiB"] {
        #expect(VMTemplate.sizeMiB(text) == VolumeSize.parseMiB(text), "\(text)")
    }
    // Stricter only on a sign, which `volume create` lets Int64 accept.
    #expect(VMTemplate.sizeMiB("+2GiB") == nil && VolumeSize.parseMiB("+2GiB") == 2048)
}
