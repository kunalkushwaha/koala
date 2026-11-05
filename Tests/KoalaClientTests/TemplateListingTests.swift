import Testing
@testable import KoalaClient

// W16: the template listings, as tables and as one template's details.

private func policy(_ name: String = "openai", version: Int = 1, downloaded: Bool = false,
                    description: String = "OpenAI, and APIs with the same shape", origin: String = "https://api.openai.com",
                    key: String = "header authorization: Bearer", options: [String] = [],
                    groups: [String] = ["chat", "embeddings", "models", "responses"],
                    defaultGroups: [String] = ["chat", "models"], modelField: String? = "model") -> TemplateListing.PolicyRow {
    .init(name: name, version: version, downloaded: downloaded, description: description, origin: origin, key: key,
          options: options, groups: groups, defaultGroups: defaultGroups, modelField: modelField)
}

@Test func policyTemplatesAreAnAlignedTable() {
    let lines = TemplateListing.policyTable([
        policy("anthropic", origin: "https://api.anthropic.com", key: "header x-api-key", defaultGroups: ["messages", "models"]),
        policy("openai", version: 2, downloaded: true),
        policy("local", origin: "http://127.0.0.1:8080", key: "none", defaultGroups: ["chat"], modelField: nil),
    ])
    #expect(lines == [
        "NAME       VERSION          SERVICE            KEY                           DEFAULT GROUPS",
        "anthropic  v1               api.anthropic.com  header x-api-key              messages, models",
        "openai     v2 (downloaded)  api.openai.com     header authorization: Bearer  chat, models",
        "local      v1               127.0.0.1:8080     none                          chat",
        "",
        "Details: koala policy templates NAME",
    ])
}

@Test func onePolicyTemplatesDetailsSayHowToUseIt() {
    #expect(TemplateListing.policyDetails(policy()) == [
        "openai v1 (built in)",
        "  about      OpenAI, and APIs with the same shape",
        "  service    https://api.openai.com",
        "  key        header authorization: Bearer",
        "  --model    pins the \"model\" field",
        "  groups     chat (default), models (default), embeddings, responses",
        "  use        koala policy create NAME --template openai --model M",
    ])
    // A GitHub App template: no model field, and its own flags.
    let github = TemplateListing.policyDetails(policy("github", downloaded: true, origin: "https://api.github.com",
                                                      key: "minted (github-app)",
                                                      options: ["--app-id ID", "--installation-id ID", "[--repo OWNER/NAME]"],
                                                      groups: ["issues-write", "read"],
                                                      defaultGroups: ["read"], modelField: nil))
    #expect(github.first == "github v1 (downloaded)")
    #expect(github.contains("  key        minted (github-app)"))
    #expect(github.contains("  groups     read (default), issues-write"))
    #expect(!github.contains { $0.hasPrefix("  --model") })
    // C28F: the template's own options, an optional one in brackets.
    // Wrapped under its column, within 100 columns.
    #expect(Array(github.suffix(2)) == [
        "  use        koala policy create NAME --template github --app-id ID --installation-id ID",
        "             [--repo OWNER/NAME]",
    ])
    #expect(github.allSatisfy { $0.count <= TemplateListing.width })
}

@Test func templateListShowsBothKindsGrouped() {
    let lines = TemplateListing.templateList(
        vm: [.init(name: "hermes", version: 1, downloaded: false, description: "The Hermes agent's gateway"),
             .init(name: "pi", version: 3, downloaded: true, description: "Pi")],
        policy: [policy("anthropic", origin: "https://api.anthropic.com"), policy("openai", version: 2, downloaded: true)])
    #expect(lines == [
        "VM templates (koala create NAME --template T)",
        "NAME    VERSION          DESCRIPTION",
        "hermes  v1               The Hermes agent's gateway",
        "pi      v3 (downloaded)  Pi",
        "",
        "Policy templates (koala policy create NAME --template T)",
        "NAME       VERSION          SERVICE",
        "anthropic  v1               api.anthropic.com",
        "openai     v2 (downloaded)  api.openai.com",
        "",
        "Details: koala template inspect T, koala policy templates NAME",
    ])
}

@Test func longDescriptionsWrapUnderTheirColumn() {
    let long = (1...40).map { "word\($0)" }.joined(separator: " ")
    let lines = TemplateListing.templateList(vm: [.init(name: "agent", version: 1, downloaded: false, description: long)],
                                             policy: [])
    let body = lines[2...].prefix { !$0.isEmpty }
    #expect(body.count > 1)
    #expect(body.allSatisfy { $0.count <= TemplateListing.width })
    // Continuation lines start exactly where the description column does.
    let column = body.first!.distance(from: body.first!.startIndex, to: body.first!.range(of: "word1")!.lowerBound)
    #expect(body.dropFirst().allSatisfy {
        $0.hasPrefix(String(repeating: " ", count: column)) && !$0.hasPrefix(String(repeating: " ", count: column + 1))
    })
    #expect(body.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ").hasSuffix(long.suffix(40)))
    // A word longer than the line stays whole.
    #expect(TemplateListing.wrap(String(repeating: "x", count: 120), 50) == [String(repeating: "x", count: 120)])
    #expect(TemplateListing.wrap("", 50) == [""])
}

@Test func everyValueIsEscaped() {
    let hostile = policy("evil", description: "a\u{1b}[2Jb", origin: "https://x\u{1b}]8;;y", key: "bearer\u{7}", options: ["--x\u{1b}[2J"])
    let all = TemplateListing.policyTable([hostile]) + TemplateListing.policyDetails(hostile)
        + TemplateListing.templateList(vm: [.init(name: "n\u{9b}", version: 1, downloaded: false, description: "d\u{202e}")],
                                       policy: [hostile])
    for line in all {
        #expect(!line.unicodeScalars.contains { $0.value == 0x1b || $0.value == 0x07 || $0.value == 0x9b || $0.value == 0x202e },
                "\(line.debugDescription)")
    }
}
