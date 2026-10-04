import Darwin
import Foundation
import KoalaAPI
import KoalaCore
import KoalaTransfer
import KoalaWorker

// W04B2A: a manager process killed while the receiving agent is paused at
// each commit step, then restarted. Startup recovery must settle the
// transfer with the receiver so status agrees with the destination.

final class StartedAgents: @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [Int32] = []
    func append(_ pid: Int32) { lock.withLock { pids.append(pid) } }
    var all: [Int32] { lock.withLock { pids } }
}

/// True when `pid` is stopped (for example at a `KOALA_TRANSFER_PAUSE` checkpoint).
func isStopped(_ pid: Int32) -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
    return Int32(info.kp_proc.p_stat) == SSTOP
}

/// The manager: `FileTransferServer` over `LocalAPIServer`, recovering
/// interrupted transfers before it serves. Prints `ready <id>=<state>,…`.
func runManager(state: URL, runID: String, stream: URL, api: URL) async throws -> Never {
    let store = try StateStore(root: state)
    let opener = WorkerTransferChannelOpener { _, _ in
        WorkerTransferTarget(streamSocket: stream, reconnectSecret: secret, runID: runID,
                             workerInstanceID: "worker-w04a2b1")
    }
    let server = FileTransferServer(store: store, channels: opener)
    let recovered = try await server.recover()
    var local = LocalAPIServer(
        socketURL: api, router: APIRouter(routes: server.routes),
        webSockets: RoutingWebSocketAttacher(["v1/file-transfers": server.streams]))
    try local.start()
    let line = "ready " + recovered.map { "\($0.id)=\($0.state.rawValue)" }
        .joined(separator: ",") + "\n"
    FileHandle.standardOutput.write(Data(line.utf8))
    while true {
        try await Task.sleep(for: .seconds(3_600))
        _ = local
    }
}

/// A manager child process of this fixture binary.
final class ManagerProcess: @unchecked Sendable {
    private let process = Process()
    private let output = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    let api: URL

    init(state: URL, runID: String, stream: URL, api: URL) throws {
        self.api = api
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["manager", state.path, runID, stream.path, api.path]
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        let exited = self.exited
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
    }

    /// The `ready` line, printed once startup recovery has finished.
    func ready(seconds: Double = 120) throws -> String {
        let descriptor = output.fileHandleForReading.fileDescriptor
        var buffer = Data()
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&request, 1, 200) > 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = read(descriptor, &bytes, bytes.count)
            guard count > 0 else { throw FixtureError.invalid("manager exited before ready") }
            buffer.append(contentsOf: bytes[0..<count])
            if let newline = buffer.firstIndex(of: 10) {
                return String(decoding: buffer[..<newline], as: UTF8.self)
            }
        }
        throw FixtureError.invalid("manager not ready")
    }

    func kill() {
        Darwin.kill(process.processIdentifier, SIGKILL)
        exited.wait()
    }
}

extension Tree {
    /// The `snapshot` of a destination holding exactly this tree.
    var snapshotValue: [String: String] {
        Dictionary(uniqueKeysWithValues: entries.map { entry -> (String, String) in
            switch entry.type {
            case .directory: (entry.path, "dir")
            case .regular: (entry.path, entry.sha256!)
            case .symlink: (entry.path, "link:" + entry.target!)
            }
        })
    }
}

private func wire(_ frame: TransferFrame, _ socket: RawWebSocket) throws {
    if case .content = frame { try socket.sendBinary(frame.encodedContent()!) }
    else { try socket.sendText(try frame.encodedMetadata()!) }
}

private func eventually(seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

func runRestart(output: URL, agent: String, faultAgent: String) async throws -> [CaseResult] {
    var results: [CaseResult] = []
    let tree = Tree.mixed()
    for (checkpoint, published) in [("before-publish", false), ("after-prepare", false),
                                    ("after-publish", true), ("after-record", true)] {
        let name = "restart-\(checkpoint)"
        diagnostic("\(name): starting")
        let root = output.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: root + "/work/pre",
                                                withIntermediateDirectories: true)
        try Data("old content".utf8).write(to: URL(fileURLWithPath: root + "/work/pre/old.txt"))
        let runID = UUID().uuidString.lowercased()
        let state = URL(fileURLWithPath: root + "/state")
        // Seed the VM and run, then release the store: the manager holds its lock.
        do { _ = try await Ledger(root: state, runID: runID) }
        let started = StartedAgents()
        let backend = HostAgentBackend(binary: faultAgent, root: root,
                                       environment: ["KOALA_TRANSFER_PAUSE": checkpoint],
                                       started: started)
        let relay = try Relay(runID: runID, backend: backend)
        defer { relay.stop() }
        let stream = relay.socketRoot.appendingPathComponent("stream.sock")
        let first = try ManagerProcess(state: state, runID: runID, stream: stream,
                                       api: relay.socketRoot.appendingPathComponent("api-1.sock"))
        _ = try first.ready()
        let before = snapshot(root + "/work/pre")

        let body = Data("""
        {"runId":"\(runID)","direction":"to-guest","guestPath":"/work/pre",
         "limits":{"maxEntries":100,"maxTotalBytes":16777216,"maxEntryBytes":16777216},
         "replacement":"replace"}
        """.utf8)
        let created = try httpRequest(first.api, method: "POST",
                                      path: "/v1/vms/vm-w04a2b1/file-transfers", body: body)
        guard let id = created.json["transferId"] as? String,
              case .success(let socket) = try retryingOpen(
                first.api, "/v1/file-transfers/\(id)/stream?runId=\(runID)") else {
            throw FixtureError.invalid("\(name): create/attach \(created.status)")
        }
        _ = try socket.receiveText(until: ["attached"])
        for frame in tree.frames() { try wire(frame, socket) }
        let paused = await eventually(seconds: 60) { started.all.first.map(isStopped) ?? false }
        let during = try httpRequest(first.api, method: "GET", path: "/v1/file-transfers/\(id)")
        first.kill()
        diagnostic("\(name): manager killed (paused=\(paused))")

        // The worker notices the lost manager, stops the agent after its exit
        // grace and settles; the restarted manager reconciles before serving.
        let second = try ManagerProcess(state: state, runID: runID, stream: stream,
                                        api: relay.socketRoot.appendingPathComponent("api-2.sock"))
        let ready = try second.ready()
        let status = try httpRequest(second.api, method: "GET", path: "/v1/file-transfers/\(id)")
        second.kill()
        let after = snapshot(root + "/work/pre")
        let clean = stagings(root + "/work").isEmpty
        let records = ((try? FileManager.default.contentsOfDirectory(
            atPath: root + WorkerTransferEndpoint.stateDirectory)) ?? []).filter { $0.hasPrefix(id) }
        let agentsGone = started.all.allSatisfy { Darwin.kill($0, 0) != 0 }
        let outcome = status.json["state"] as? String
        let digest = status.json["manifestDigest"] as? String
        let code = status.json["errorCode"] as? String
        let settled = published
            ? outcome == "completed" && digest == tree.digest && after == tree.snapshotValue
                && records == ["\(id).committed"]
            : outcome == "failed" && code == "TRANSFER_INTERRUPTED" && digest == nil
                && after == before && records.isEmpty
        let passed = paused && during.json["state"] as? String == "committing"
            && ready.contains("\(id)=\(outcome ?? "-")") && settled && clean && agentsGone
        let detail = "paused=\(paused) during=\(during.json["state"] ?? "-") " +
            "recovered=\(ready.contains(id)) state=\(outcome ?? "-") error=\(code ?? "-") " +
            "digest=\(digest == tree.digest) published=\(after == tree.snapshotValue) " +
            "preserved=\(after == before) records=\(records) clean=\(clean)"
        diagnostic("\(passed ? "PASS" : "FAIL") \(name): \(detail)")
        results.append(CaseResult(name: name, passed: passed, detail: detail))
    }
    return results
}
