import Foundation
import Testing
@testable import KoalaClient

// B01F1: `koala policy test` parses a stored policy's name or a draft file,
// a request, and the body fields; anything else is a usage error.

@Test func policyTestParsesANameOrADraft() throws {
    let stored = try CLIArguments.parse(["policy", "test", "openai-main", "POST", "/v1/chat/completions", "--model", "m"])
    #expect(stored.verb == "policy-test" && stored.arguments == ["openai-main", "POST", "/v1/chat/completions"])
    #expect(stored.models == ["m"] && stored.file == nil)
    let draft = try CLIArguments.parse(["policy", "test", "-f", "p.json", "GET", "/v1/models?limit=5",
                                        "--field", "user=a=b", "--json"])
    #expect(draft.file == "p.json" && draft.arguments == ["GET", "/v1/models?limit=5"] && draft.json)
    #expect(draft.fields == [.init(name: "user", value: "a=b")])
}

@Test func policyTestRefusesWhatItCantTest() {
    for arguments in [
        ["policy", "test", "p", "GET"],                                    // no target
        ["policy", "test", "-f", "p.json", "p", "GET", "/v1/x"],           // a name and a file
        ["policy", "test", "p", "get", "/v1/x"],                           // method in capitals
        ["policy", "test", "p", "GET", "v1/x"],                            // a path
        ["policy", "test", "p", "POST", "/v1/x", "--model", "a", "--field", "model=b"],  // model twice
        ["policy", "test", "p", "POST", "/v1/x", "--field", "=b"],
        ["policy", "list", "--field", "a=b"],
        ["policy", "list", "--model", "m"],
    ] {
        #expect(throws: CLIUsageError.self, "\(arguments)") { try CLIArguments.parse(arguments) }
    }
    // --model still applies to policy create.
    #expect((try? CLIArguments.parse(["policy", "create", "p", "--template", "openai", "--model", "m"]))?.models == ["m"])
}
