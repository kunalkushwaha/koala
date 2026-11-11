import KoalaSystem
import Foundation
import KoalaAPI
import Testing
@testable import KoalaClient

// W09A2B: `cp` sides, the helper trust check and the raw transfer stream
// client against the real local server.

private func parse(_ line: String) throws -> ParsedCommand {
    try CLIArguments.parse(line.split(separator: " ").map(String.init))
}

@Test func copySidesNameExactlyOneVM() throws {
    #expect(try CopySide.pair("./input.txt", "build:/tmp/input.txt") == ("./input.txt", "build", "/tmp/input.txt", true))
    #expect(try CopySide.pair("build:/tmp/out", "out") == ("out", "build", "/tmp/out", false))
    let id = "1f703db6-499b-4cf9-b696-2158322721c1"
    #expect(try CopySide.pair("\(id):/", "/tmp/root") == ("/tmp/root", id, "/", false), "a VM ID and the guest root")
    #expect(try CopySide.parse("./a:b") == .host("./a:b"), "a host name with a colon after a slash")
    #expect(try CopySide.parse("/abs/a:b") == .host("/abs/a:b"))
    #expect(try CopySide.parse("Build:/x") == .host("Build:/x"), "an upper-case prefix is not a VM name")
    for bad in ["a b", "vm:/x vm:/y", "vm:relative x", "vm:/dir/ x"] {
        let parts = bad.split(separator: " ").map(String.init)
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) {
            _ = try CopySide.pair(parts[0], parts.count > 1 ? parts[1] : "x")
        }
    }
    let command = try parse("cp --replace --transfer-helper /opt/k/koala-transfer --json ./a dev:/tmp/a")
    #expect(command.verb == "cp" && command.replace && command.transferHelper == "/opt/k/koala-transfer"
            && command.json && command.arguments == ["./a", "dev:/tmp/a"])
    for bad in ["cp ./a", "cp ./a ./b", "cp a:/x b:/y", "cp ./a dev:tmp", "start --replace dev",
                "stats --transfer-helper /x dev", "cp ./a ./b ./c"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try parse(bad) }
    }
}

@Test func theTransferHelperMustBeOwnedAndUnwritableByOthers() throws {
    let directory = URL(fileURLWithPath: "/tmp/kcp-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o755])
    defer { try? FileManager.default.removeItem(at: directory) }
    let helper = directory.appendingPathComponent("koala-transfer")
    try Data("#!/bin/sh\n".utf8).write(to: helper)
    chmod(helper.path, 0o755)
    try TransferHelperTrust.check(helper.path)
    let koala = directory.appendingPathComponent("koala")
    try Data().write(to: koala)
    // L01B1: the helper's real path (macOS's /tmp is /private/tmp; Linux's is /tmp).
    let resolved = try #require(realpath(helper.path, nil))
    let real = String(cString: resolved)
    free(resolved)
    #expect(try TransferHelperTrust.locate(explicit: nil, executable: koala.path).path == real,
            "the default is koala-transfer beside the real koala")
    chmod(helper.path, 0o775)
    #expect(throws: TransferHelperTrust.Refusal.self) { try TransferHelperTrust.check(helper.path) }
    chmod(helper.path, 0o644)
    #expect(throws: TransferHelperTrust.Refusal.self) { try TransferHelperTrust.check(helper.path) }
    chmod(helper.path, 0o755)
    #expect(throws: TransferHelperTrust.Refusal.untrusted("\(helper.path) is owned by another user")) {
        try TransferHelperTrust.check(helper.path, uid: geteuid() + 1)
    }
    chmod(directory.path, 0o777)
    #expect(throws: TransferHelperTrust.Refusal.self, "a world-writable directory lets others swap it") {
        try TransferHelperTrust.check(helper.path)
    }
    chmod(directory.path, 0o755)
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
    #expect(throws: TransferHelperTrust.Refusal.self, "a link is not followed") { try TransferHelperTrust.check(link.path) }
    #expect(throws: TransferHelperTrust.Refusal.missing("no transfer helper at \(directory.path)/none")) {
        try TransferHelperTrust.check(directory.path + "/none")
    }
}

/// Echoes text and binary frames, then ends on a text "end".
private actor RawEchoSession: LocalWebSocketSession {
    nonisolated var maximumBinaryFrameBytes: Int { 16 + (64 << 10) }
    func attached() async throws -> LocalWebSocketOutbound {
        .text(Data(#"{"kind":"attached","acknowledgedBytes":131072,"acknowledgedEntries":3}"#.utf8))
    }
    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        switch message {
        case .binary(let data): return [.binary(data)]
        case .text(let data):
            if data == Data("end".utf8) {
                return [.text(Data(#"{"kind":"completed","manifestDigest":"sha256:00"}"#.utf8))]
            }
            return [.text(data)]
        }
    }
    func poll() async throws -> [LocalWebSocketOutbound] { [] }
    func detach() async {}
}

private struct RawAttacher: LocalWebSocketAttaching {
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        guard request.path == "/v1/file-transfers/t-1/stream", request.query["runId"] == "run-1" else {
            return .rejected(.failure(status: 429, code: "TRANSFER_BUSY", message: "busy",
                                      retryable: true, requestID: request.requestID))
        }
        return .accepted(RawEchoSession())
    }
}

// A stalled stream fails the test instead of the whole suite (W09A3).
@Test(.timeLimit(.minutes(1))) func transferStreamsCarryRawFramesBothWays() async throws {
    let directory = URL(fileURLWithPath: "/tmp/kts-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("manager.sock")
    let server = LocalAPIServer(socketURL: socket, router: APIRouter(routes: []), webSockets: RawAttacher())
    try server.start()
    defer { server.stop() }
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: socket))
    let stream = try await client.openTransferStream(transferID: "t-1", runID: "run-1")
    guard case .text(let attached) = try await stream.receive() else { Issue.record("no attached"); return }
    #expect(String(decoding: attached, as: UTF8.self).contains("\"acknowledgedBytes\":131072"))
    let content = Data(repeating: 0, count: 16) + Data([0x00, 0xff, 0x1b]) + Data(repeating: 0x41, count: 65_533)
    #expect(content.count == TransferStream.maximumBinaryBytes)
    try await stream.sendBinary(content)
    #expect(try await stream.receive() == .binary(content), "a full-size content frame round-trips unchanged")
    try await stream.sendText(Data(#"{"kind":"ack","bytes":1,"entries":1}"#.utf8))
    #expect(try await stream.receive() == .text(Data(#"{"kind":"ack","bytes":1,"entries":1}"#.utf8)))
    await #expect(throws: AttachError.self, "an oversized frame is refused locally") {
        try await stream.sendBinary(content + Data([0]))
    }
    try await stream.sendText(Data("end".utf8))
    guard case .text(let completed) = try await stream.receive() else { Issue.record("no completion"); return }
    #expect(String(decoding: completed, as: UTF8.self).contains("completed"))
    await stream.close()
    do {
        _ = try await client.openTransferStream(transferID: "t-2", runID: "run-1")
        Issue.record("a refused stream opened")
    } catch let error as AttachError {
        #expect(error == .refused(status: 429, code: "TRANSFER_BUSY", message: "busy", retryable: true))
    }
}

@Test func bodylessPostsCarryAZeroLength() async throws {
    let directory = URL(fileURLWithPath: "/tmp/kbp-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("manager.sock")
    let route = APIRoute(method: "POST", pathPattern: "/v1/file-transfers/{id}/cancel") { request in
        .json(status: 202, ["transferId": request.pathParameters["id"] ?? ""], headers: [:])
    }
    let server = LocalAPIServer(socketURL: socket, router: APIRouter(routes: [route]))
    try server.start()
    defer { server.stop() }
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: socket))
    let answer = try await client.cancelFileTransfer(id: "t-1")
    #expect(answer["transferId"] as? String == "t-1", "a bodyless POST is not sent chunked")
}
