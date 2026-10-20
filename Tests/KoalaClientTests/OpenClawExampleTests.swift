import KoalaSystem
import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaClient

// The OpenClaw example (examples/openclaw) is not run on Koala. Its script
// runs here against a stand-in `koala` that records each call; every call
// must parse with the real CLI parser, and its VM must be a valid spec.

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
private let example = root.appendingPathComponent("examples/openclaw")

/// Records each call (one argument per line, then a marker), and answers
/// as a manager with nothing yet, or (`FAKE_EXISTING=1`) with the policy,
/// token and volume already there.
private let standIn = #"""
#!/bin/bash
{ for a in "$@"; do printf '%s\n' "$a"; done; printf '%s\n' '--end-of-call--'; } >>"$FAKE_LOG"
case "$1 ${2:-}" in
  "policy list") [[ -n "${FAKE_EXISTING:-}" ]] && echo "claw-openai  enabled  openai v1"; exit 0 ;;
  "secret inspect") [[ -n "${FAKE_EXISTING:-}" ]] && exit 0; echo "error 404 NOT_FOUND" >&2; exit 1 ;;
  "secret set") cat >"$FAKE_LOG.secret"; exit 0 ;;
  "volume list") echo "NAME  STATE"; [[ -n "${FAKE_EXISTING:-}" ]] && echo "claw-state  ready"; exit 0 ;;
  "logs "*) echo "gateway line"; exit 0 ;;
esac
exit 0
"""#

private struct Run {
    let status: Int32
    let calls: [[String]]
    let output: String
    let secret: String?
}

private func openclaw(_ arguments: [String], existing: Bool = false) throws -> Run {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("openclaw-example-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fake = directory.appendingPathComponent("koala"), log = directory.appendingPathComponent("calls")
    try standIn.write(to: fake, atomically: true, encoding: .utf8)
    chmod(fake.path, 0o755)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = [example.appendingPathComponent("openclaw.sh").path] + arguments
    var environment = ProcessInfo.processInfo.environment
    environment["KOALA"] = fake.path
    environment["FAKE_LOG"] = log.path
    environment["FAKE_EXISTING"] = existing ? "1" : nil
    environment["KOALA_SOCKET"] = nil
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    let lines = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    var calls: [[String]] = [], current: [String] = []
    for line in lines.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
        if line == "--end-of-call--" { calls.append(current); current = [] } else if !line.isEmpty || !current.isEmpty { current.append(line) }
    }
    let secret = try? String(contentsOf: URL(fileURLWithPath: log.path + ".secret"), encoding: .utf8)
    return Run(status: process.terminationStatus, calls: calls, output: output, secret: secret)
}

private func verbs(_ calls: [[String]]) -> [String] {
    calls.map { call in
        ["policy", "secret", "volume"].contains(call.first ?? "") ? call.prefix(2).joined(separator: " ") : call.first ?? ""
    }
}

@Test func theOpenClawExampleScriptsAreValidShell() throws {
    for (shell, file) in [("/bin/bash", "openclaw.sh"), ("/bin/sh", "vm/start.sh")] {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: shell)
        check.arguments = ["-n", example.appendingPathComponent(file).path]
        try check.run(); check.waitUntilExit()
        #expect(check.terminationStatus == 0, "\(file)")
    }
    let start = try String(contentsOf: example.appendingPathComponent("vm/start.sh"), encoding: .utf8)
    for expected in ["openclaw onboard", "--non-interactive --accept-risk", "--gateway-bind lan --gateway-port 18789",
                     "--gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN",
                     "--custom-base-url http://openai.broker.koala.internal/v1", "--custom-model-id \"$KOALA_MODEL\"",
                     "config set --batch-json", "gateway --bind lan --port 18789"] {
        #expect(start.contains(expected), "\(expected)")
    }
}

@Test func openClawUpMakesThePolicyTokenVolumeAndAValidVM() throws {
    let run = try openclaw(["up"])
    #expect(run.status == 0, "\(run.output)")
    #expect(verbs(run.calls) == ["policy list", "policy create", "secret inspect", "secret set", "volume list",
                                 "volume create", "create", "start", "exec"], "\(run.calls.map { $0.prefix(3) })")
    for call in run.calls {
        #expect(throws: Never.self, "\(call.prefix(4))") { _ = try CLIArguments.parse(call) }
    }
    #expect(run.calls[1] == ["policy", "create", "claw-openai", "--template", "openai", "--model", "gpt-4.1-mini"])
    #expect(run.calls[3] == ["secret", "set", "claw-gateway-token", "--value-stdin"])
    #expect(run.calls[5] == ["volume", "create", "claw-state", "--size", "4GiB", "--wait"])
    // The token went to the secret from stdin, and was printed once, never in argv.
    let token = try #require(run.secret)
    #expect(token.range(of: "^[0-9a-f]{48}$", options: .regularExpression) != nil)
    #expect(run.output.contains("  \(token)\n") && !run.calls.joined().contains { $0.contains(token) })

    let command = try CLIArguments.parse(run.calls[6])
    let spec = try FlagSpec.make(command)
    let validated = try ConfigurationParser.validateVMSpec(JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys]))
    let decoded = try #require(try JSONSerialization.jsonObject(with: validated.canonicalData) as? [String: Any])
    let process = try #require(decoded["process"] as? [String: Any])
    #expect(process["user"] as? String == "root" && process["entrypoint"] as? [String] == ["/bin/sh"]
            && process["workingDirectory"] as? String == "/app" && process["arguments"] as? [String] == ["/openclaw/vm/start.sh"])
    let environment = try #require(process["environment"] as? [String: String])
    #expect(environment == ["HOME": "/home/node", "OPENCLAW_DISABLE_BONJOUR": "1", "KOALA_MODEL": "gpt-4.1-mini",
                            "KOALA_UI_PORT": "18789"])
    let folder = try #require(realpath(example.path, nil).map { pointer -> String in
        defer { free(pointer) }; return String(cString: pointer)
    })
    #expect(FlagSpec.authorityLines(spec) == [
        "publish tcp 127.0.0.1:18789 -> 18789 (loopback)", "volume claw-state -> /home/node/.openclaw (rw)",
        "mount \(folder) -> /openclaw (ro)", "internet off", "broker openai -> policy claw-openai",
        "secret claw-gateway-token -> $OPENCLAW_GATEWAY_TOKEN",
    ])
    #expect(run.calls[8].starts(with: ["exec", "--user", "node", "claw", "--", "node", "-e"]))
    #expect(run.output.contains("Control UI: http://127.0.0.1:18789"))
}

@Test func openClawUpTakesItsOptionsAndReusesWhatExists() throws {
    let run = try openclaw(["up", "--model", "mistral-small-latest", "--origin", "https://api.mistral.ai", "--port", "18800"])
    #expect(run.status == 0, "\(run.output)")
    #expect(run.calls[1] == ["policy", "create", "claw-openai", "--template", "openai", "--model", "mistral-small-latest",
                             "--origin", "https://api.mistral.ai"])
    let spec = try FlagSpec.make(try CLIArguments.parse(try #require(run.calls.first { $0.first == "create" })))
    let environment = try #require((spec["process"] as? [String: Any])?["environment"] as? [String: String])
    #expect(environment["KOALA_MODEL"] == "mistral-small-latest" && environment["KOALA_UI_PORT"] == "18800")
    #expect(FlagSpec.authorityLines(spec).first == "publish tcp 127.0.0.1:18800 -> 18789 (loopback)")

    let again = try openclaw(["up"], existing: true)
    #expect(again.status == 0, "\(again.output)")
    #expect(verbs(again.calls) == ["policy list", "secret inspect", "volume list", "create", "start", "exec"])
    #expect(again.secret == nil && !again.output.contains("gateway token, which"))
    for text in ["using the policy claw-openai", "using the stored gateway token", "using the volume claw-state"] {
        #expect(again.output.contains(text), "\(text)")
    }
}

@Test func openClawsOtherCommandsAreKoalaCommands() throws {
    let list = try openclaw(["approve"])
    #expect(list.status == 0 && list.calls == [["exec", "--user", "node", "claw", "--", "openclaw", "devices", "list"]])
    let approve = try openclaw(["approve", "req-1"])
    #expect(approve.calls == [["exec", "--user", "node", "claw", "--", "openclaw", "devices", "approve", "req-1"]])
    let logs = try openclaw(["logs", "5"])
    #expect(logs.status == 0 && logs.calls == [["logs", "claw"]] && logs.output.contains("gateway line"))
    let down = try openclaw(["down"])
    #expect(down.calls == [["stop", "claw", "--wait", "--timeout", "300"], ["rm", "claw", "--wait", "--timeout", "300"]])
    let forget = try openclaw(["down", "--forget"])
    #expect(verbs(forget.calls) == ["stop", "rm", "volume rm", "secret rm", "policy rm"])
    #expect(forget.output.contains("koala credential rm claw-openai"))
    for call in list.calls + approve.calls + logs.calls + forget.calls {
        #expect(throws: Never.self, "\(call.prefix(4))") { _ = try CLIArguments.parse(call) }
    }
    let usage = try openclaw([])
    #expect(usage.status == 2 && usage.calls.isEmpty && usage.output.contains("openclaw.sh up"))
}
