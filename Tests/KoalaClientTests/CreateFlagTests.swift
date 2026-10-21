import KoalaSystem
import Foundation
import KoalaConfiguration
import Testing
@testable import KoalaClient

// W11: VM definitions without hand-written JSON: the create flags, their
// authority lines, and `koala edit`'s SpecEditor.

private func parse(_ words: [String]) throws -> ParsedCommand { try CLIArguments.parse(words) }
private func parse(_ line: String) throws -> ParsedCommand { try parse(line.split(separator: " ").map(String.init)) }

private func canonical(_ spec: Any) throws -> Data {
    try ConfigurationParser.validateVMSpec(JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys])).canonicalData
}

/// The VM document as `koala edit` validates it.
private func canonicalSpec(_ document: Data) throws -> Data {
    _ = try ConfigurationParser.validate(document)
    let object = try #require(try JSONSerialization.jsonObject(with: document) as? [String: Any])
    return try canonical(try #require(object["spec"]))
}

@Test func theHermesFlagsMakeTheSameSpecAsItsFile() throws {
    // The page's command before W11 was this file (example-hermes.md at 7243f88).
    let file: [String: Any] = [
        "name": "hermes", "mode": "service", "profile": "lean",
        "image": ["kind": "oci", "reference": "docker.io/nousresearch/hermes-agent:latest", "platform": "\(HostPlatform.guest)"],
        "resources": ["vcpus": 2, "memoryMiB": 2048, "diskMiB": 6144],
        "process": ["arguments": ["gateway", "run"],
                    "environment": ["API_SERVER_ENABLED": "true", "API_SERVER_HOST": "0.0.0.0"]],
        "network": ["internet": false, "allow": [["kind": "broker", "name": "openai", "policy": "hermes-openai"]],
                    "publish": [["protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 8642, "guestPort": 8642]]],
        "shares": [], "volumes": [["name": "hermes-data", "destination": "/opt/data", "readOnly": false]], "secrets": [],
    ]
    let command = try parse(["create", "hermes", "--image", "docker.io/nousresearch/hermes-agent:latest",
                             "--mode", "service", "--profile", "lean", "--cpus", "2", "--memory", "2048", "--disk", "6144",
                             "--env", "API_SERVER_ENABLED=true", "--env", "API_SERVER_HOST=0.0.0.0",
                             "--no-internet", "--broker", "openai=hermes-openai",
                             "--publish", "8642:8642", "--volume", "hermes-data:/opt/data", "--wait", "--", "gateway", "run"])
    #expect(command.arguments == ["hermes", "gateway", "run"] && command.trailing == ["gateway", "run"])
    let flags = try FlagSpec.make(command)
    #expect(try canonical(flags) == (try canonical(file)))
    #expect(FlagSpec.authorityLines(flags) == [
        "publish tcp 127.0.0.1:8642 -> 8642 (loopback)", "volume hermes-data -> /opt/data (rw)",
        "internet off", "broker openai -> policy hermes-openai",
    ])
}

@Test func processNetworkAndSecretFlagsShapeTheSpec() throws {
    let spec = try FlagSpec.make(try parse([
        "create", "agent", "--image", "alpine", "--entrypoint", "/bin/sh", "--user", "app:app", "--workdir", "/work",
        "--host-service", "127.0.0.1:5432,6379", "--host-service", "[::1]:53/udp", "--broker", "a=p1", "--broker", "b.2=p_2",
        "--secret-env", "gh-token=GH_TOKEN", "--secret-file", "tls-cert=/etc/tls.pem", "--", "-c", "echo 'hi there'"]))
    let process = try #require(spec["process"] as? [String: Any])
    #expect(process["entrypoint"] as? [String] == ["/bin/sh"] && process["arguments"] as? [String] == ["-c", "echo 'hi there'"])
    #expect(process["user"] as? String == "app:app" && process["workingDirectory"] as? String == "/work")
    let network = try #require(spec["network"] as? [String: Any])
    #expect(network["internet"] as? Bool == true && (network["publish"] as? [Any])?.isEmpty == true)
    _ = try canonical(spec)
    #expect(FlagSpec.authorityLines(spec) == [
        "internet on", "broker a -> policy p1", "broker b.2 -> policy p_2",
        "host-service 127.0.0.1:5432,6379/tcp", "host-service ::1:53/udp",
        "secret gh-token -> $GH_TOKEN", "secret tls-cert -> file /etc/tls.pem",
    ])
    // No process, network or secret flags: none of those keys.
    let plain = try FlagSpec.make(try parse("create x --image a"))
    #expect(plain["process"] == nil && plain["network"] == nil && plain["secrets"] == nil)
    // exec and run keep their arguments as before.
    #expect(try parse("exec vm -- ls -l").arguments == ["vm", "ls", "-l"])
}

@Test func createFlagMisuseFailsBeforeAnythingIsSent() {
    for bad in [
        ["create", "x", "--image", "a", "--"],
        ["create", "x", "--image", "a", "extra"],
        ["create", "-f", "f.json", "--env", "A=B"],
        ["create", "-f", "f.json", "--no-internet"],
        ["create", "-f", "f.json", "--", "x"],
        ["create", "x", "--image", "a", "--env", "NOEQUALS"],
        ["create", "x", "--image", "a", "--broker", "openai"],
        ["create", "x", "--image", "a", "--broker", "a:b=c"],
        ["create", "x", "--image", "a", "--broker", "=p"],
        ["create", "x", "--image", "a", "--host-service", "127.0.0.1"],
        ["create", "x", "--image", "a", "--host-service", "127.0.0.1:0"],
        ["create", "x", "--image", "a", "--host-service", "127.0.0.1:80/sctp"],
        ["create", "x", "--image", "a", "--host-service", ":80"],
        ["create", "x", "--image", "a", "--secret-env", "s=1BAD"],
        ["create", "x", "--image", "a", "--secret-env", "s="],
        ["create", "x", "--image", "a", "--secret-file", "s=relative"],
        ["create", "x", "--image", "a", "--secret-file", "a:b=/x"],
        ["exec", "vm", "--broker", "a=b", "--", "ls"],
        ["run", "--image", "a", "--no-internet", "--", "ls"],
        ["edit"], ["edit", "a", "b"], ["edit", "a", "--broker", "x=y"],
    ] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad.joined(separator: " "))) { _ = try parse(bad) }
    }
    #expect((try? parse("edit web --wait"))?.verb == "edit")
}

@Test func specEditorWritesAPrivateFileAndJudgesTheEdit() throws {
    let spec: [String: Any] = ["name": "web", "mode": "service", "image": ["kind": "oci", "reference": "alpine", "platform": "\(HostPlatform.guest)"]]
    let original = try SpecEditor.document(spec: spec)
    let temporary = NSTemporaryDirectory()
    let path = try SpecEditor.write(original, name: "../web", temporary: temporary)
    defer { SpecEditor.remove(path) }
    #expect((path as NSString).lastPathComponent == "vm.json", "a name that is not plain cannot pick the path")
    var info = stat()
    #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    #expect(stat((path as NSString).deletingLastPathComponent, &info) == 0 && info.st_mode & 0o777 == 0o700)
    #expect(FileManager.default.contents(atPath: path) == original)

    #expect(SpecEditor.evaluate(original: original, path: path, canonicalSpec: canonicalSpec) == .unchanged)
    // A different layout of the same spec is no change either.
    try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: original)).write(to: URL(fileURLWithPath: path))
    #expect(SpecEditor.evaluate(original: original, path: path, canonicalSpec: canonicalSpec) == .unchanged)
    // A real change.
    var edited = spec; edited["network"] = ["internet": false, "allow": [], "publish": []]
    try SpecEditor.document(spec: edited).write(to: URL(fileURLWithPath: path))
    guard case .changed(let changed) = SpecEditor.evaluate(original: original, path: path, canonicalSpec: canonicalSpec)
    else { Issue.record("expected a change"); return }
    #expect(changed == (try canonical(edited)))
    // Invalid: broken JSON, an unknown field.
    try Data("{\"apiVersion\": ".utf8).write(to: URL(fileURLWithPath: path))
    guard case .invalid = SpecEditor.evaluate(original: original, path: path, canonicalSpec: canonicalSpec) else {
        Issue.record("broken JSON must be invalid"); return
    }
    var unknown = spec; unknown["surprise"] = true
    try SpecEditor.document(spec: unknown).write(to: URL(fileURLWithPath: path))
    guard case .invalid = SpecEditor.evaluate(original: original, path: path, canonicalSpec: canonicalSpec) else {
        Issue.record("an unknown field must be invalid"); return
    }
    #expect(SpecEditor.evaluate(original: original, path: "/nonexistent/koala-edit", canonicalSpec: canonicalSpec)
            == .invalid(reason: "the file is gone"))
}

@Test func theEditorIsVisualThenEditorThenViAndGetsThePathAsOneWord() throws {
    #expect(SpecEditor.editorCommand(environment: [:]) == ["/bin/sh", "-c", "vi \"$1\"", "sh"])
    #expect(SpecEditor.editorCommand(environment: ["EDITOR": "nano"])[2] == "nano \"$1\"")
    #expect(SpecEditor.editorCommand(environment: ["EDITOR": "nano", "VISUAL": "code --wait"])[2] == "code --wait \"$1\"")
    #expect(SpecEditor.editorCommand(environment: ["EDITOR": "nano", "VISUAL": "  "])[2] == "nano \"$1\"")
    // An editor with arguments edits a path with a space in it.
    let directory = NSTemporaryDirectory() + "koala edit test \(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = directory + "/web.json"
    try Data("a".utf8).write(to: URL(fileURLWithPath: path))
    let words = SpecEditor.editorCommand(environment: ["EDITOR": "printf '%s' b >>"])
    let process = Process()
    process.executableURL = URL(fileURLWithPath: words[0])
    process.arguments = Array(words.dropFirst()) + [path]
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0 && FileManager.default.contents(atPath: path) == Data("ab".utf8))
}
