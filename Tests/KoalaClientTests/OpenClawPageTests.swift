import Darwin
import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaClient

// D09: the OpenClaw page is not run on Koala, but its commands must at
// least be what koala parses and its spec what the manager accepts.

private let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("docs/user-guide/example-openclaw.md")

/// Shell words of one command line: '…' literal, "…" with \" \\ \$ escapes
/// and `$(cat FILE)` replaced (trailing newlines dropped, as the shell does).
private func words(_ line: String, files: [String: String]) throws -> [String] {
    var result: [String] = [], word = "", inWord = false
    var characters = Array(line)[...]
    while let c = characters.popFirst() {
        switch c {
        case " ", "\t":
            if inWord { result.append(word); word = ""; inWord = false }
        case "'":
            inWord = true
            while let d = characters.popFirst(), d != "'" { word.append(d) }
        case "\"":
            inWord = true
            while let d = characters.popFirst(), d != "\"" {
                if d == "\\", let e = characters.first, "\"\\$".contains(e) { word.append(characters.removeFirst()); continue }
                if d == "$", characters.starts(with: "(cat ") {
                    let rest = String(characters)
                    let end = try #require(rest.firstIndex(of: ")"))
                    let name = String(rest[rest.index(rest.startIndex, offsetBy: 5)..<end])
                    var content = try #require(files[name], "no file \(name)")
                    while content.hasSuffix("\n") { content.removeLast() }
                    word += content
                    characters = characters.dropFirst(rest.distance(from: rest.startIndex, to: end) + 1)
                    continue
                }
                word.append(d)
            }
        default:
            inWord = true; word.append(c)
        }
    }
    if inWord { result.append(word) }
    return result
}

@Test func theOpenClawPagesCommandsMakeAValidSpec() throws {
    let text = try String(contentsOf: page, encoding: .utf8)
    let blocks = text.components(separatedBy: "```json\n").dropFirst().map { $0.components(separatedBy: "\n```")[0] }
    #expect(blocks.count == 1)
    let config = try #require(blocks.first) + "\n"
    // OpenClaw's own configuration: valid JSON, the gateway's must-haves, the broker as the provider.
    let seeded = try #require(try JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
    let gateway = try #require(seeded["gateway"] as? [String: Any])
    #expect(gateway["mode"] as? String == "local" && gateway["bind"] as? String == "lan")
    let provider = try #require(((seeded["models"] as? [String: Any])?["providers"] as? [String: Any])?["koala"] as? [String: Any])
    #expect(provider["baseUrl"] as? String == "http://openai.broker.koala.internal/v1"
            && provider["api"] as? String == "openai-completions")

    // The page's koala commands, with line continuations joined.
    let joined = text.replacingOccurrences(of: "\\\n", with: " ")
    let lines = joined.components(separatedBy: "\n").filter { $0.hasPrefix("koala ") }
    for line in lines {
        let argv = Array(try words(line, files: ["openclaw-config.json": config]).dropFirst())
        #expect(throws: Never.self, "\(line.prefix(60))") { _ = try CLIArguments.parse(argv) }
    }
    #expect(!lines.contains { $0.hasPrefix("koala create") && $0.contains("--template") },
            "the VM is made with flags, not a template file")
    let create = try #require(lines.first { $0.hasPrefix("koala create claw ") })
    let command = try CLIArguments.parse(Array(try words(create, files: ["openclaw-config.json": config]).dropFirst()))
    let spec = try FlagSpec.make(command)
    let validated = try ConfigurationParser.validateVMSpec(JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys]))
    let decoded = try #require(try JSONSerialization.jsonObject(with: validated.canonicalData) as? [String: Any])
    let process = try #require(decoded["process"] as? [String: Any])
    #expect(process["user"] as? String == "root" && process["entrypoint"] as? [String] == ["/bin/sh"]
            && process["workingDirectory"] as? String == "/app")
    let environment = try #require(process["environment"] as? [String: String])
    #expect(environment["KOALA_OPENCLAW_CONFIG"] == String(config.dropLast()), "the file, as $(cat …) gives it")
    #expect((decoded["network"] as? [String: Any])?["internet"] as? Bool == false)
    #expect(FlagSpec.authorityLines(spec) == [
        "publish tcp 127.0.0.1:18789 -> 18789 (loopback)", "volume claw-state -> /home/node/.openclaw (rw)",
        "internet off", "broker openai -> policy claw-openai", "secret claw-gateway-token -> $OPENCLAW_GATEWAY_TOKEN",
    ])
    // The start script is valid sh.
    let arguments = try #require(process["arguments"] as? [String])
    #expect(arguments.first == "-c" && arguments.count == 2)
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/bin/sh")
    check.arguments = ["-n", "-c", arguments[1]]
    try check.run(); check.waitUntilExit()
    #expect(check.terminationStatus == 0)
}
