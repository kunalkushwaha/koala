import Foundation
import Testing
@testable import KoalaClient

// B01B1: `koala policy templates | create | upgrade` parse strictly, and their
// flags apply to them only.

private func parse(_ line: String) throws -> ParsedCommand {
    try CLIArguments.parse(line.split(separator: " ").map(String.init))
}

@Test func policyTemplateCommandsParse() throws {
    #expect(try parse("policy templates --json").verb == "policy-templates")
    let create = try parse("policy create hermes-openai --template openai --model a --model b --allow chat,models "
                           + "--allow responses --credential key.1 --origin https://api.example.com --tls-pin ab "
                           + "--value-stdin --replace --json")
    #expect(create.verb == "policy-create" && create.arguments == ["hermes-openai"] && create.template == "openai")
    #expect(create.models == ["a", "b"] && create.allow == ["chat", "models", "responses"])
    #expect(create.credential == "key.1" && create.origin == "https://api.example.com" && create.tlsPin == "ab")
    #expect(create.valueStdin && create.replace && create.json && !create.printOnly)
    #expect(try parse("policy create p --template openai --print").printOnly)
    let upgrade = try parse("policy upgrade p --yes")
    #expect(upgrade.verb == "policy-upgrade" && upgrade.yes && upgrade.arguments == ["p"])
}

@Test func policyTemplateCommandsRefuseMisuse() {
    // W16: `policy templates NAME` shows one template; two names are still misuse.
    for bad in ["policy templates a b", "policy create p", "policy create --template openai",
                "policy create p q --template openai", "policy create .p --template openai",
                "policy create p --template openai --credential a/b",
                "policy create p --template openai --print --value-stdin",
                "policy create p --template openai --print --replace",
                "policy upgrade", "policy upgrade p q", "policy upgrade .p",
                "policy add -f x --model m", "policy add -f x --template openai", "list --print",
                "policy upgrade p --print", "cp a vm:/b --template t", "policy list --yes",
                "secret set s --allow x", "create vm --image i --origin https://x"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try parse(bad) }
    }
    // Flags that gained a second verb still refuse the others.
    #expect(throws: CLIUsageError.self) { _ = try parse("list --replace") }
    #expect(throws: CLIUsageError.self) { _ = try parse("system install --yes") }
    #expect(throws: CLIUsageError.self) { _ = try parse("policy inspect p --value-stdin") }
    #expect((try? parse("cp a vm:/b --replace")) != nil)
    #expect((try? parse("system uninstall --purge --yes")) != nil)
}
