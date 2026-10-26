import KoalaSystem
import Foundation
import KoalaAPI
import Testing
@testable import KoalaClient

// W09A3: registry and secret commands: parsing, value input bounds, and a
// binary upload with exactly one Content-Type against the real server.

private func parse(_ line: String) throws -> ParsedCommand {
    try CLIArguments.parse(line.split(separator: " ").map(String.init))
}

@Test func credentialCommandsParseStrictly() throws {
    let login = try parse("registry login registry.example:5000 --username dev --password-stdin --json")
    #expect(login.verb == "registry-login" && login.arguments == ["registry.example:5000"]
            && login.username == "dev" && login.passwordStdin && login.json)
    #expect(try parse("registry logout 0b3c").verb == "registry-logout")
    let set = try parse("secret set build-token --value-stdin")
    #expect(set.verb == "secret-set" && set.valueStdin && set.arguments == ["build-token"])
    #expect(try parse("secret inspect a.b_c-1").verb == "secret-inspect")
    #expect(try parse("secret rm x").verb == "secret-rm")
    for bad in ["registry login r", "registry login https://r --username u", "registry login r/path --username u",
                "registry login r --username u extra", "secret set", "secret set .hidden", "secret set a/b",
                "secret set ok extra", "secret inspect ok --value-stdin", "list --username u",
                "secret set ok --password-stdin", "registry login r --username u --value-stdin",
                "registry logout"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try parse(bad) }
    }
    #expect(!CredentialNames.validSecret(String(repeating: "a", count: 129)))
    #expect(CredentialNames.validSecret(String(repeating: "a", count: 128)))
}

@Test func anInlineValueIsNeverEchoedInAUsageError() {
    do {
        _ = try parse("registry login r --username u --password=hunter2-canary")
        Issue.record("an unknown option parsed")
    } catch CLIUsageError.invalid(let message) {
        #expect(message == "unknown option --password" && !message.contains("hunter2"))
    } catch { Issue.record("\(error)") }
}

private func readThroughPipe(_ bytes: [UInt8]) throws -> [UInt8] {
    var fds: [Int32] = [0, 0]
    #expect(pipe(&fds) == 0)
    let (readEnd, writeEnd) = (fds[0], fds[1])
    let writer = Thread {
        bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = write(writeEnd, buffer.baseAddress! + offset, buffer.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
        close(writeEnd)
    }
    writer.start()
    defer { close(readEnd) }
    return try SecretInput.read(descriptor: readEnd)
}

@Test func valuesAreBoundedAndNewlinesFollowTheSource() throws {
    var line = try readThroughPipe(Array("s3cret\r\n".utf8))
    SecretInput.trimLine(&line)
    #expect(line == Array("s3cret".utf8), "a password line drops one CR LF")
    var two = Array("a\n\n".utf8)
    SecretInput.trimLine(&two)
    #expect(two == Array("a\n".utf8), "only one line end is dropped")
    let binary: [UInt8] = [0, 1, 0xff, 0x0a]
    #expect(try readThroughPipe(binary) == binary, "--value-stdin keeps bytes exactly")
    let limit = [UInt8](repeating: 0x41, count: SecretInput.maximumBytes)
    #expect(try readThroughPipe(limit).count == SecretInput.maximumBytes)
    #expect(throws: SecretInput.Failure.tooLarge) { _ = try readThroughPipe(limit + [0x41]) }
    #expect(try readThroughPipe([]).isEmpty)
    var wiped: [UInt8] = [1, 2, 3]
    SecretInput.wipe(&wiped)
    #expect(wiped.isEmpty)
}

@Test func binaryUploadsCarryOneContentType() async throws {
    let directory = URL(fileURLWithPath: "/tmp/kcr-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("manager.sock")
    let route = APIRoute(method: "POST", pathPattern: "/v1/secrets/{name}",
                         bodyPolicy: .binary(contentType: "application/octet-stream", maximumBytes: 64 << 10)) { request in
        .json(status: 200, ["byteCount": request.body.count, "first": Int(request.body.first ?? 0)], headers: [:])
    }
    let server = LocalAPIServer(socketURL: socket, router: APIRouter(routes: [route]))
    try server.start()
    defer { server.stop() }
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: socket))
    let answer = try await client.setSecret(name: "build-token", value: Data([0x00, 0xff, 0x0a]))
    #expect(answer["byteCount"] as? Int == 3 && answer["first"] as? Int == 0,
            "the server's binary policy accepted exactly one octet-stream Content-Type")
}
