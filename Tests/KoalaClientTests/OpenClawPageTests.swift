import Darwin
import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaClient

// D09: the OpenClaw page is not run on Koala, but its commands must at
// least be what koala parses, and its spec what the manager accepts.

private let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("docs/user-guide/example-openclaw.md")

/// The commands of a shell block, as word lists: `\` + newline joins lines,
/// an unquoted newline ends a command, '…' is literal (newlines too), and
/// "…" takes \" \\ \$ escapes. Enough for the page, not a shell.
private func commands(_ block: String) -> [[String]] {
    var result: [[String]] = [], words: [String] = [], word = "", inWord = false
    var characters = Array(block)[...]
    func endWord() { if inWord { words.append(word); word = ""; inWord = false } }
    func endCommand() { endWord(); if !words.isEmpty { result.append(words); words = [] } }
    while let c = characters.popFirst() {
        switch c {
        case "\\" where characters.first == "\n": characters.removeFirst()
        case "\n": endCommand()
        case " ", "\t": endWord()
        case "'":
            inWord = true
            while let d = characters.popFirst(), d != "'" { word.append(d) }
        case "\"":
            inWord = true
            while let d = characters.popFirst(), d != "\"" {
                if d == "\\", let e = characters.first, "\"\\$".contains(e) { word.append(characters.removeFirst()) }
                else { word.append(d) }
            }
        default: inWord = true; word.append(c)
        }
    }
    endCommand()
    return result
}

@Test func theOpenClawPagesCommandsMakeAValidSpec() throws {
    let text = try String(contentsOf: page, encoding: .utf8)
    #expect(!text.contains("```json"), "no JSON for the user to write: Koala's flags and OpenClaw's own command")
    let blocks = text.components(separatedBy: "```sh\n").dropFirst().map { $0.components(separatedBy: "\n```")[0] }
    let all = blocks.flatMap(commands).filter { $0.first == "koala" }
    // Every koala command on the page parses.
    for argv in all {
        #expect(throws: Never.self, "\(argv.prefix(4))") { _ = try CLIArguments.parse(Array(argv.dropFirst())) }
    }
    #expect(!all.contains { $0.count > 1 && $0[1] == "create" && $0.contains("--template") },
            "the VM is made with flags, not a template file")

    let argv = try #require(all.first { $0.starts(with: ["koala", "create", "claw"]) })
    let command = try CLIArguments.parse(Array(argv.dropFirst()))
    let spec = try FlagSpec.make(command)
    let validated = try ConfigurationParser.validateVMSpec(JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys]))
    let decoded = try #require(try JSONSerialization.jsonObject(with: validated.canonicalData) as? [String: Any])
    let process = try #require(decoded["process"] as? [String: Any])
    #expect(process["user"] as? String == "root" && process["entrypoint"] as? [String] == ["/bin/sh"]
            && process["workingDirectory"] as? String == "/app")
    let environment = try #require(process["environment"] as? [String: String])
    #expect(environment["HOME"] == "/home/node")
    #expect(FlagSpec.authorityLines(spec) == [
        "publish tcp 127.0.0.1:18789 -> 18789 (loopback)", "volume claw-state -> /home/node/.openclaw (rw)",
        "internet off", "broker openai -> policy claw-openai", "secret claw-gateway-token -> $OPENCLAW_GATEWAY_TOKEN",
    ])
    // The model the policy allows is the one OpenClaw is set up with.
    let policy = try #require(all.first { $0.starts(with: ["koala", "policy", "create", "claw-openai"]) })
    let model = try #require(policy.firstIndex(of: "--model").map { policy[$0 + 1] })
    #expect(environment["KOALA_MODEL"] == model)

    // The start script: OpenClaw's own onboarding, through the broker, then
    // the gateway; and it is valid sh.
    let arguments = try #require(process["arguments"] as? [String])
    #expect(arguments.first == "-c" && arguments.count == 2)
    let script = arguments[1]
    for expected in ["openclaw onboard", "--non-interactive --accept-risk", "--gateway-bind lan --gateway-port 18789",
                     "--gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN",
                     "--custom-base-url http://openai.broker.koala.internal/v1", "--custom-model-id \"$KOALA_MODEL\"",
                     "gateway --bind lan --port 18789"] {
        #expect(script.contains(expected), "\(expected)")
    }
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/bin/sh")
    check.arguments = ["-n", "-c", script]
    try check.run(); check.waitUntilExit()
    #expect(check.terminationStatus == 0)
}
