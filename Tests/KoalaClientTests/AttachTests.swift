import KoalaSystem
import Foundation
import KoalaAPI
import Testing
@testable import KoalaClient

// W09A1: run/exec/attach parsing, exit mapping, the detach escape, the
// JSON/stdout rule, and the attach client against the real local server.

private func parse(_ line: String) throws -> ParsedCommand {
    try CLIArguments.parse(line.split(separator: " ").map(String.init))
}

@Test func executionCommandsParseStrictly() throws {
    let exec = try parse("exec -it --user root --workdir /tmp --env A=1 --env B=x=y --timeout 5 --result-file r.json dev -- /bin/sh -c echo")
    #expect(exec.verb == "exec" && exec.interactive && exec.terminal && exec.user == "root"
            && exec.workdir == "/tmp" && exec.environment == ["A": "1", "B": "x=y"]
            && exec.hasTimeout && exec.timeoutSeconds == 5 && exec.resultFile == "r.json")
    #expect(exec.arguments == ["dev", "/bin/sh", "-c", "echo"], "argv after -- is kept exactly")
    let run = try parse("run --image alpine:3 --cpus 2 --memory 1024 --detach --json -- sleep 1")
    #expect(run.verb == "run" && run.image == "alpine:3" && run.cpus == 2 && run.detach && run.json
            && run.arguments == ["sleep", "1"])
    let attach = try parse("attach --no-stdin --cursor 42 e-1")
    #expect(attach.verb == "attach" && attach.noStdin && attach.cursor == 42 && attach.arguments == ["e-1"])
    #expect(try parse("execution inspect e-1").verb == "execution-inspect")
    #expect(try parse("execution cancel --wait e-1").verb == "execution-cancel")
    for bad in ["exec dev", "run -- true", "run --image a --mode job -- true", "run --image a --detach -it -- true",
                "exec --json dev -- true", "run --image a --json -- true", "attach", "attach --json e-1",
                "exec --env NOEQUALS dev -- true", "create x --image a --detach", "stop --user root dev",
                "exec -t --json dev -- sh"] {
        #expect(throws: CLIUsageError.self, Comment(rawValue: bad)) { _ = try parse(bad) }
    }
    #expect((try? parse("exec --json --result-file r.json dev -- true")) != nil, "--json with a result file is allowed")
    #expect((try? parse("exec -t --json --result-file r dev -- sh")) != nil,
            "a PTY with --json is allowed when the JSON goes to a result file")
}

@Test func exitCodesFollowTheDurableResult() {
    #expect(ExecutionExit.code(reason: "exited", exitCode: 7, signal: nil) == 7)
    #expect(ExecutionExit.code(reason: "exited", exitCode: 300, signal: nil) == 255)
    #expect(ExecutionExit.code(reason: "signaled", exitCode: nil, signal: 15) == 143)
    #expect(ExecutionExit.code(reason: "timed_out", exitCode: 124, signal: nil) == 124)
    #expect(ExecutionExit.code(reason: "cancelled", exitCode: nil, signal: nil) == 130)
    #expect(ExecutionExit.code(reason: "lost", exitCode: 0, signal: nil) == 125)
    #expect(ExecutionExit.code(reason: nil, exitCode: 0, signal: nil) == 125, "no reason is never success")
    #expect(ExecutionExit.code(result: ["reason": "exited", "exitCode": 124]) == 124,
            "a real exit 124 keeps its code; the reason disambiguates")
}

@Test func theDetachEscapeForwardsEverythingElse() {
    var escape = DetachEscape()
    #expect(escape.feed([0x61, 0x62]) == ([0x61, 0x62], false))
    #expect(escape.feed([0x1d]) == ([], false), "a lone Ctrl-] is held")
    #expect(escape.feed([0x78]) == ([0x1d, 0x78], false), "then forwarded with the next byte")
    #expect(escape.feed([0x1d, 0x1d]) == ([0x1d], false), "a doubled Ctrl-] forwards one and holds one")
    #expect(escape.feed([0x64]) == ([], true), "Ctrl-] d detaches")
    var split = DetachEscape()
    #expect(split.feed([0x41, 0x1d]) == ([0x41], false))
    #expect(split.feed([0x64, 0x42]) == ([], true), "the sequence may span reads; nothing after it is forwarded")
}

@Test func jsonNeverSharesStdoutWithWorkloadBytes() {
    #expect(!ExecutionOutputPolicy.jsonAllowed(verb: "exec", detach: false, resultFile: nil))
    #expect(ExecutionOutputPolicy.jsonAllowed(verb: "exec", detach: false, resultFile: "r"))
    #expect(!ExecutionOutputPolicy.jsonAllowed(verb: "run", detach: false, resultFile: nil))
    #expect(ExecutionOutputPolicy.jsonAllowed(verb: "run", detach: true, resultFile: nil))
    #expect(ExecutionOutputPolicy.jsonAllowed(verb: "execution-inspect", detach: false, resultFile: nil))
}

// MARK: The attach client against the real server

/// Echoes stdin as stdout frames and ends with a result on stdin_eof.
private actor EchoSession: LocalWebSocketSession {
    private var sequence: UInt64 = 0
    private(set) var detached = 0
    let mode: String
    init(mode: String = "pipes") { self.mode = mode }

    func attached() async throws -> LocalWebSocketOutbound {
        .text(Data(#"{"type":"attached","executionId":"e-1","mode":"\#(mode)","write":true}"#.utf8))
    }
    func receive(_ message: LocalWebSocketInbound) async throws -> [LocalWebSocketOutbound] {
        switch message {
        case .binary(let data):
            guard data.first == 0 else { return [] }
            sequence += 1
            var frame = Data([mode == "pty" ? 3 : 1])
            frame.append(contentsOf: withUnsafeBytes(of: sequence.bigEndian) { Array($0) })
            frame.append(data.dropFirst())
            return [.binary(frame)]
        case .text(let data):
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            switch object?["type"] as? String {
            case "stdin_eof":
                return [.text(Data(#"{"type":"execution_result","result":{"reason":"exited","exitCode":7}}"#.utf8))]
            case "resize":
                return [.text(Data(#"{"type":"gap","from":5,"through":9}"#.utf8))]
            default: return []
            }
        }
    }
    func poll() async throws -> [LocalWebSocketOutbound] { [] }
    func detach() async { detached += 1 }
}

private struct EchoAttacher: LocalWebSocketAttaching {
    let session: EchoSession
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        guard request.path.hasPrefix("/v1/executions/e-1/attach"), request.query["runId"] == "run-1" else {
            return .rejected(.failure(status: 409, code: "STALE_RUN", message: "stale run",
                                      retryable: false, requestID: request.requestID))
        }
        return .accepted(session)
    }
}

private func startServer(_ directory: URL, session: EchoSession) throws -> (LocalAPIServer, URL) {
    let socket = directory.appendingPathComponent("manager.sock")
    let server = LocalAPIServer(socketURL: socket, router: APIRouter(routes: []),
                                webSockets: EchoAttacher(session: session))
    try server.start()
    return (server, socket)
}

// A stalled stream fails the test instead of the whole suite (W09A3).
@Test(.timeLimit(.minutes(1))) func attachCarriesBinaryBytesAndTheResult() async throws {
    let directory = URL(fileURLWithPath: "/tmp/ka-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let session = EchoSession()
    let (server, socket) = try startServer(directory, session: session)
    defer { server.stop() }
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: socket))
    let attachment = try await client.attach(executionID: "e-1", runID: "run-1", write: true)
    var iterator = attachment.events.makeAsyncIterator()
    #expect(try await iterator.next() == .attached(mode: "pipes", write: true))
    let bytes = Data([0x00, 0xff, 0xfe, 0x0a, 0x1b, 0x5b, 0x32, 0x4a]) + Data(repeating: 0x41, count: 70_000)
    try attachment.sendStdin(bytes)  // two frames: 64 KiB and the rest
    guard case .output(let channel, let sequence, let first)? = try await iterator.next(),
          case .output(_, let second, let rest)? = try await iterator.next() else {
        Issue.record("no output frames"); return
    }
    #expect(channel == 1 && sequence == 1 && second == 2 && first + rest == bytes,
            "NUL, invalid UTF-8 and escape bytes arrive unchanged and in order")
    try await attachment.send(.resize(columns: 120, rows: 40))
    #expect(try await iterator.next() == .gap(from: 5, through: 9))
    try await attachment.send(.stdinEOF)
    guard case .result(let result)? = try await iterator.next() else { Issue.record("no result"); return }
    let object = try #require(JSONSerialization.jsonObject(with: result) as? [String: Any])
    #expect(ExecutionExit.code(result: object) == 7)
    await attachment.close()
    for _ in 0..<40 where await session.detached == 0 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(await session.detached == 1, "closing releases the reservation exactly once")
}

// A stalled stream fails the test instead of the whole suite (W09A3).
@Test(.timeLimit(.minutes(1))) func attachRefusalsAreReportedWithTheAPIEnvelope() async throws {
    let directory = URL(fileURLWithPath: "/tmp/ka-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let (server, socket) = try startServer(directory, session: EchoSession())
    defer { server.stop() }
    let client = KoalaClient(configuration: KoalaClientConfiguration(socket: socket))
    do {
        _ = try await client.attach(executionID: "e-1", runID: "run-stale", write: true)
        Issue.record("a stale run attached")
    } catch let error as AttachError {
        #expect(error == .refused(status: 409, code: "STALE_RUN", message: "stale run", retryable: false))
    }
}

// C31 (#383): a person at a terminal sees only the command's output, and one line
// when it fails; piped output keeps every bookkeeping line for scripts.
@Test func executionNoticesAreQuietOnlyForAPersonAtATerminal() {
    #expect(!ExecutionNotice.showsStart(stderrIsTerminal: true), "no `execution ID` line in a terminal")
    #expect(ExecutionNotice.showsStart(stderrIsTerminal: false), "scripts still read the ID")
    #expect(!ExecutionNotice.showsOutcome(stderrIsTerminal: true, code: 0), "success is silent in a terminal")
    for code: Int32 in [1, 3, 124, 125, 130, 137] {
        #expect(ExecutionNotice.showsOutcome(stderrIsTerminal: true, code: code), "a failure says so: \(code)")
    }
    #expect(ExecutionNotice.showsOutcome(stderrIsTerminal: false, code: 0), "piped output keeps the line")
    #expect(ExecutionNotice.detached(executionID: "d4a4dd78-c77a-479f-80c3-21279ce77b85")
            == "started; follow it with: koala attach d4a4dd78-c77a-479f-80c3-21279ce77b85")
    #expect(ExecutionNotice.detached(executionID: "d4a4dd78-c77a-479f-80c3-21279ce77b85").count <= 100)
}
