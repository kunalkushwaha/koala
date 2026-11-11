import Foundation
import KoalaSystem
import Testing
@testable import KoalaConfiguration

// W14: agent VM templates: the format, parameters, substitution, rendering
// and the built-ins.

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func hermes() throws -> [String: Any] {
    let data = try Data(contentsOf: root.appendingPathComponent("examples/hermes/template.json"))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func data(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }

/// The Hermes template with one change.
private func hermes(_ change: (inout [String: Any]) -> Void) throws -> Data {
    var object = try hermes()
    change(&object)
    return try data(object)
}

private func failure(_ body: () throws -> Any) -> ConfigurationError? {
    do { _ = try body(); return nil } catch let error as ConfigurationError { return error } catch { return nil }
}

private func object(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func builtInVMTemplatesAreCompiledInAndMatchTheirFiles() throws {
    #expect(Set(VMTemplate.builtIn.keys) == ["hermes"])
    #expect(VMTemplate.builtIn.count == BuiltInVMTemplates.json.count, "every built-in parses")
    // D10: examples/NAME/template.json, for the examples that have one.
    let examples = root.appendingPathComponent("examples")
    let names = try FileManager.default.contentsOfDirectory(atPath: examples.path).filter {
        FileManager.default.fileExists(atPath: examples.appendingPathComponent("\($0)/template.json").path)
    }
    #expect(Set(names) == Set(BuiltInVMTemplates.json.keys))
    for name in names {
        let text = try String(contentsOf: examples.appendingPathComponent("\(name)/template.json"), encoding: .utf8)
        #expect(BuiltInVMTemplates.json[name] == text, "examples/\(name)/template.json is embedded byte for byte")
    }
    // Every built-in renders with its defaults.
    for template in VMTemplate.builtIn.values {
        _ = try template.render(vm: "check", settings: [])
    }
}

@Test func hermesRendersTheGuidesSpecWithItsLabels() throws {
    // W11's test document: the guide's `koala create hermes …` command.
    let guide: [String: Any] = [
        "name": "hermes", "mode": "service", "profile": "lean",
        "image": ["kind": "oci", "reference": "docker.io/nousresearch/hermes-agent:latest", "platform": "\(HostPlatform.guest)"],
        "resources": ["vcpus": 2, "memoryMiB": 2048, "diskMiB": 6144],
        "process": ["arguments": ["gateway", "run"],
                    "environment": ["API_SERVER_ENABLED": "true", "API_SERVER_HOST": "0.0.0.0"]],
        "network": ["internet": false, "allow": [["kind": "broker", "name": "openai", "policy": "hermes-openai"]],
                    "publish": [["protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 8642, "guestPort": 8642]]],
        "shares": [], "volumes": [["name": "hermes-data", "destination": "/opt/data", "readOnly": false]], "secrets": [],
        "labels": ["koala.dev/template": "hermes", "koala.dev/template-version": "1", "koala.dev/template-source": "built-in"],
    ]
    let template = try #require(VMTemplate.builtIn["hermes"])
    let rendered = try template.render(vm: "hermes", settings: [])
    #expect(rendered.spec == (try ConfigurationParser.validateVMSpec(try data(guide)).canonicalData))
    // The guide's policy step: `koala policy create hermes-openai --template openai --model gpt-4.1-mini`.
    #expect(rendered.policies == [.init(name: "hermes-openai", template: "openai", credential: "hermes-openai",
                                        origin: "https://api.openai.com", tlsPin: nil, groups: nil, models: ["gpt-4.1-mini"])])
    #expect(rendered.volumes == [.init(name: "hermes-data", sizeMiB: 2048)])
    // The guide's four `hermes config set` lines, then a restart.
    let setup = try #require(rendered.setup)
    #expect(setup.commands.map(\.arguments) == [
        ["hermes", "config", "set", "model.provider", "custom"],
        ["hermes", "config", "set", "model.base_url", "http://openai.broker.koala.internal/v1"],
        ["hermes", "config", "set", "model.default", "gpt-4.1-mini"],
        ["hermes", "config", "set", "model.api_key", "koala-brokered"],
    ])
    #expect(setup.restart && setup.readyTimeoutSeconds == 300 && setup.ready?.arguments.first == "curl")
    #expect(rendered.notes.first == "The gateway's API is on http://127.0.0.1:8642; check it with: curl -s http://127.0.0.1:8642/health")
    #expect(rendered.values["credential"] == "hermes-openai" && rendered.values["vm"] == "hermes")
}

@Test func parametersAreSubstitutedIntoValuesOnly() throws {
    let template = try #require(VMTemplate.builtIn["hermes"])
    let rendered = try template.render(vm: "agent-2", settings: [
        ("port", "18642"), ("model", "mistral-small"), ("origin", "https://api.mistral.ai"),
        ("tls-pin", String(repeating: "ab", count: 32)), ("credential", "mistral"),
    ], source: "file")
    let spec = try object(rendered.spec)
    let network = try #require(spec["network"] as? [String: Any])
    let publish = try #require((network["publish"] as? [[String: Any]])?.first)
    // A string that is exactly an integer reference becomes the number.
    #expect(publish["hostPort"] as? Int == 18642)
    #expect((network["allow"] as? [[String: Any]])?.first?["policy"] as? String == "agent-2-openai")
    #expect((spec["volumes"] as? [[String: Any]])?.first?["name"] as? String == "agent-2-data")
    #expect((spec["labels"] as? [String: String])?["koala.dev/template-source"] == "file")
    // W15: a template from `koala template update`.
    let downloaded = try object(try template.render(vm: "agent-2", settings: [], source: "downloaded").spec)
    #expect((downloaded["labels"] as? [String: String])?["koala.dev/template-source"] == "downloaded")
    #expect(rendered.policies.first == .init(name: "agent-2-openai", template: "openai", credential: "mistral",
                                             origin: "https://api.mistral.ai", tlsPin: String(repeating: "ab", count: 32),
                                             groups: nil, models: ["mistral-small"]))
    #expect(rendered.setup?.commands[2].arguments.last == "mistral-small")
    #expect(rendered.notes[0].contains("http://127.0.0.1:18642") && rendered.notes[2].contains("koala exec agent-2 "))

    // Substituted text is not scanned again, and can't change the structure.
    let literal = try template.render(vm: "x", settings: [("model", "{{vm}}\"}, {\"a\": [")])
    #expect(literal.setup?.commands[2].arguments.last == "{{vm}}\"}, {\"a\": [")
    #expect(literal.policies.first?.models == ["{{vm}}\"}, {\"a\": ["])

    // An integer inside a longer string is its decimal text.
    let notes = try hermes { $0["notes"] = ["port {{port}}!"] }
    #expect(try VMTemplate.parse(notes).render(vm: "x", settings: [("port", "7")]).notes == ["port 7!"])
}

@Test func settingsAreRefusedBeforeRendering() throws {
    let template = try #require(VMTemplate.builtIn["hermes"])
    let cases: [([(String, String)], String)] = [
        ([("nope", "1")], "nope"),
        ([("model", "a"), ("model", "b")], "model"),
        ([("port", "12a")], "port"), ([("port", "-1")], "port"), ([("port", "+5")], "port"),
        ([("port", " 5")], "port"), ([("port", "2147483648")], "port"), ([("port", "")], "port"),
        ([("model", String(repeating: "m", count: 257))], "model"),
        ([("model", "a\u{1B}[31m")], "model"), ([("model", "a\nb")], "model"), ([("model", "a\u{85}")], "model"),
    ]
    for (settings, pointer) in cases {
        let error = failure { try template.render(vm: "x", settings: settings) }
        #expect(error?.code == "INVALID_PARAMETER" && error?.pointer == pointer, "\(settings)")
    }
    // A parameter without a default must be set.
    let required = try VMTemplate.parse(try hermes {
        var parameters = $0["parameters"] as! [String: Any]
        parameters["model"] = ["description": "The model"]
        $0["parameters"] = parameters
    })
    let error = failure { try required.render(vm: "x", settings: []) }
    #expect(error?.code == "INVALID_PARAMETER" && error?.message.contains("--set model=") == true)
    #expect(try required.render(vm: "x", settings: [("model", "m")]).policies.first?.models == ["m"])
    // Values that pass here still meet the spec's parser.
    let bad = failure { try template.render(vm: "x", settings: [("image", "")]) }
    #expect(bad?.pointer.hasPrefix("/vm/image") == true, "\(String(describing: bad))")
    let port = failure { try template.render(vm: "x", settings: [("port", "70000")]) }
    #expect(port?.pointer.hasPrefix("/vm/network/publish/0/hostPort") == true, "\(String(describing: port))")
    // A VM name the derived names can't carry.
    #expect(failure { try template.render(vm: "Hermes", settings: []) }?.pointer.hasPrefix("/vm/") == true)
}

@Test func resourceOverridesReplaceTheTemplatesResources() throws {
    let template = try #require(VMTemplate.builtIn["hermes"])
    let spec = try object(try template.render(vm: "x", settings: [], overrides: .init(vcpus: 4, memoryMiB: 4096)).spec)
    let resources = try #require(spec["resources"] as? [String: Any])
    #expect(resources["vcpus"] as? Int == 4 && resources["memoryMiB"] as? Int == 4096 && resources["diskMiB"] as? Int == 6144)
}

// W14B: --internet / --no-internet.
@Test func internetOverrideReplacesTheTemplatesChoiceAndNothingElse() throws {
    let hermes = try #require(VMTemplate.builtIn["hermes"])
    let plain = try hermes.render(vm: "x", settings: [])
    #expect(plain.templateInternet == false)
    let on = try hermes.render(vm: "x", settings: [], overrides: .init(internet: true))
    #expect(on.templateInternet == false, "the template's own value, not the override")
    var expected = try object(plain.spec), actual = try object(on.spec)
    var network = try #require(expected["network"] as? [String: Any])
    #expect(network["internet"] as? Bool == false)
    network["internet"] = true
    expected["network"] = network
    // Only network.internet differs: the grants, ports, resources and the rest are the template's.
    #expect(NSDictionary(dictionary: actual).isEqual(to: expected))
    let off = try hermes.render(vm: "x", settings: [], overrides: .init(internet: false))
    #expect(off.spec == plain.spec, "--no-internet on a template that has it off changes nothing")
    // With resources too, both apply.
    actual = try object(try hermes.render(vm: "x", settings: [], overrides: .init(vcpus: 4, internet: true)).spec)
    #expect((actual["network"] as? [String: Any])?["internet"] as? Bool == true
            && (actual["resources"] as? [String: Any])?["vcpus"] as? Int == 4
            && (actual["resources"] as? [String: Any])?["memoryMiB"] as? Int == 2048)

    // A template with no network has the internet; --no-internet adds a network with nothing else.
    let bare = try VMTemplate.parse(try data([
        "format": 1, "name": "bare", "version": 1, "description": "d",
        "vm": ["mode": "service", "image": ["kind": "oci", "reference": "docker.io/library/alpine:3",
                                             "platform": HostPlatform.guest],
               "process": ["arguments": ["sleep", "3600"]]],
    ]))
    let open = try bare.render(vm: "b", settings: [])
    #expect(open.templateInternet == true)
    let closed = try bare.render(vm: "b", settings: [], overrides: .init(internet: false))
    #expect(closed.templateInternet == true)
    let closedSpec = try object(closed.spec), openSpec = try object(open.spec)
    let closedNetwork = try #require(closedSpec["network"] as? [String: Any])
    #expect(closedNetwork["internet"] as? Bool == false)
    #expect((closedNetwork["allow"] as? [Any])?.isEmpty == true && (closedNetwork["publish"] as? [Any])?.isEmpty == true)
    // An internet override alone adds no default resources.
    #expect(NSDictionary(dictionary: closedSpec["resources"] as? [String: Any] ?? [:])
            .isEqual(to: openSpec["resources"] as? [String: Any] ?? [:]))
    #expect(try object(try bare.render(vm: "b", settings: [], overrides: .init(internet: true)).spec)["network"]
            .flatMap { ($0 as? [String: Any])?["internet"] as? Bool } == true)
}

@Test func malformedTemplatesFailWithTheirPointer() throws {
    func pointer(_ data: Data) -> String? {
        let error = failure { try VMTemplate.parse(data) }
        return error?.code == "INVALID_TEMPLATE" ? error?.pointer : "unexpected: \(String(describing: error))"
    }
    func parameter(_ name: String, _ value: Any) throws -> Data {
        try hermes { var p = $0["parameters"] as! [String: Any]; p[name] = value; $0["parameters"] = p }
    }
    func vm(_ change: @escaping (inout [String: Any]) -> Void) throws -> Data {
        try hermes { var vm = $0["vm"] as! [String: Any]; change(&vm); $0["vm"] = vm }
    }
    let original = try Data(contentsOf: root.appendingPathComponent("examples/hermes/template.json"))
    let duplicate = Data(String(decoding: original, as: UTF8.self)
        .replacingOccurrences(of: "\"version\": 1,", with: "\"version\": 1, \"version\": 2,").utf8)
    let cases: [(Data, String)] = [
        (try hermes { $0["surprise"] = true }, "/surprise"),
        (try hermes { $0["format"] = 2 }, "/format"),
        (try hermes { $0["name"] = "Hermes" }, "/name"),
        (try hermes { $0["version"] = 0 }, "/version"),
        (try hermes { $0["description"] = "" }, "/description"),
        (try hermes { $0.removeValue(forKey: "vm") }, "/vm"),
        (duplicate, "/version"),
        (try parameter("vm", ["description": "x"]), "/parameters/vm"),
        (try parameter("Bad", ["description": "x"]), "/parameters/Bad"),
        (try parameter("x", ["description": "x", "type": "bool"]), "/parameters/x/type"),
        (try parameter("x", ["description": "x", "type": "integer", "default": "1"]), "/parameters/x/default"),
        (try parameter("x", ["description": "x", "type": "integer", "default": -1]), "/parameters/x/default"),
        (try parameter("x", ["description": "x", "default": "{{model}}"]), "/parameters/x/default"),
        (try parameter("x", ["description": "x", "extra": 1]), "/parameters/x/extra"),
        (try vm { $0["name"] = "hermes" }, "/vm/name"),
        (try vm { $0["labels"] = ["koala.dev/template": "other"] }, "/vm/labels/koala.dev/template"),
        (try vm { $0["mode"] = "{{nope}}" }, "/vm/mode"),
        (try vm { $0["mode"] = "service{{" }, "/vm/mode"),
        (try vm { $0["mode"] = "{{ vm }}" }, "/vm/mode"),
        (try hermes { $0["policies"] = [["name": "p", "template": "openai", "scope": "all"]] }, "/policies/0/scope"),
        (try hermes { $0["policies"] = [["name": "p", "template": "openai", "groups": []]] }, "/policies/0/groups"),
        (try hermes { $0["policies"] = Array(repeating: ["name": "p", "template": "openai"], count: 9) }, "/policies"),
        (try hermes { $0["policies"] = Array(repeating: ["name": "p", "template": "openai"], count: 2) }, "/policies/1/name"),
        (try hermes { $0["volumes"] = [["name": "v", "size": "2TB"]] }, "/volumes/0/size"),
        (try hermes { $0["volumes"] = [["name": "v", "size": "64MiB"]] }, "/volumes/0/size"),
        (try hermes { $0["setup"] = ["ready": ["command": ["true"], "timeoutSeconds": 0]] }, "/setup/ready/timeoutSeconds"),
        (try hermes { $0["setup"] = ["commands": [["command": []]]] }, "/setup/commands/0/command"),
        (try hermes { $0["setup"] = ["commands": [["command": ["", "a"]]]] }, "/setup/commands/0/command"),
        (try hermes { $0["setup"] = ["restart": "yes"] }, "/setup/restart"),
        (try hermes { $0["setup"] = ["shell": "rm -rf /"] }, "/setup/shell"),
        (try hermes { $0["notes"] = [String(repeating: "n", count: 301)] }, "/notes/0"),
        (try hermes { $0["notes"] = ["a\u{1B}[2J"] }, "/notes/0"),
        (try hermes { $0["notes"] = Array(repeating: "n", count: 17) }, "/notes"),
        (Data(repeating: 0x20, count: VMTemplate.maximumBytes + 1), ""),
        (Data("{\"format\": 1,".utf8), ""),
    ]
    for (document, expected) in cases {
        #expect(pointer(document) == expected, "\(expected)")
    }
}

@Test func renderingChecksWhatOnlyTheRenderedTemplateShows() throws {
    // A job VM: koala create --template starts the VM and leaves it running.
    let job = try VMTemplate.parse(try hermes { var vm = $0["vm"] as! [String: Any]; vm["mode"] = "job"; $0["vm"] = vm })
    #expect(failure { try job.render(vm: "x", settings: []) }?.pointer == "/vm/mode")
    // Every policy and volume a template makes is used by its VM.
    let unusedPolicy = try VMTemplate.parse(try hermes {
        var policies = $0["policies"] as! [[String: Any]]
        policies.append(["name": "{{vm}}-spare", "template": "anthropic"])
        $0["policies"] = policies
    })
    #expect(failure { try unusedPolicy.render(vm: "x", settings: []) }?.pointer == "/policies/1/name")
    let unusedVolume = try VMTemplate.parse(try hermes { $0["volumes"] = [["name": "{{vm}}-data", "size": "2GiB"],
                                                                            ["name": "{{vm}}-spare", "size": "1GiB"]] })
    #expect(failure { try unusedVolume.render(vm: "x", settings: []) }?.pointer == "/volumes/1/name")
    // A parameterized size is checked once it has a value.
    let sized = try VMTemplate.parse(try hermes {
        var parameters = $0["parameters"] as! [String: Any]
        parameters["size"] = ["description": "The data volume's size", "default": "2GiB"]
        $0["parameters"] = parameters
        $0["volumes"] = [["name": "{{vm}}-data", "size": "{{size}}"]]
    })
    #expect(try sized.render(vm: "x", settings: [("size", "4GiB")]).volumes == [.init(name: "x-data", sizeMiB: 4096)])
    #expect(failure { try sized.render(vm: "x", settings: [("size", "lots")]) }?.pointer == "/volumes/0/size")
}

@Test func referencesAreFoundInOrder() throws {
    #expect(try VMTemplate.references("a {{vm}}-{{port}} b", "") == ["vm", "port"])
    #expect(try VMTemplate.references("no references }} here", "") == [])
    #expect(throws: ConfigurationError.self) { try VMTemplate.references("{{vm}", "") }
    #expect(throws: ConfigurationError.self) { try VMTemplate.references("{{{vm}}}", "") }
}

@Test func theGuidesExampleTemplateParsesAndRenders() throws {
    let page = try String(contentsOf: root.appendingPathComponent("docs/user-guide/templates.md"), encoding: .utf8)
    let blocks = page.components(separatedBy: "```json\n").dropFirst().map { $0.components(separatedBy: "\n```")[0] }
    #expect(blocks.count == 1)
    let template = try VMTemplate.parse(Data(try #require(blocks.first).utf8))
    let rendered = try template.render(vm: "my-agent", settings: [("port", "9000")], source: "file")
    let spec = try object(rendered.spec)
    #expect((spec["labels"] as? [String: String])?["koala.dev/template"] == "my-agent")
    #expect(rendered.policies.map(\.name) == ["my-agent-openai"] && rendered.volumes.map(\.name) == ["my-agent-data"])
    #expect(rendered.notes == ["It listens on http://127.0.0.1:9000"])
}
