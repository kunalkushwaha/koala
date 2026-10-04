import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
import KoalaAPI
@_spi(Testing) import KoalaCore
import KoalaTransfer
@_spi(Testing) import KoalaWorker
import SystemPackage

// W04A2B1: transfers through FileTransferService → channel opener → worker
// stream socket → relay → koala-transfer.
//
//   koala-guest-transfer-fixture host OUTPUT AGENT FAULT_AGENT
//   koala-guest-transfer-fixture lean OUTPUT F02 EXEC_STATUS AGENT
//   koala-guest-transfer-fixture job OUTPUT F02 EXEC_STATUS AGENT BUSYBOX
//   koala-guest-transfer-fixture restart OUTPUT AGENT FAULT_AGENT
//   koala-guest-transfer-fixture manager STATE_ROOT RUN_ID STREAM_SOCKET API_SOCKET
//   koala-guest-transfer-fixture copy OUTPUT F02 F08 EXEC_STATUS AGENT HOST_HELPER
//   koala-guest-transfer-fixture client push|pull API VM RUN HELPER STATE FROM TO

enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String {
        switch self { case .invalid(let value): "invalid fixture: \(value)" }
    }
}

struct CaseResult: Codable {
    let name: String
    let passed: Bool
    let detail: String
}

private struct Report: Codable {
    let mode: String
    let cases: [CaseResult]
}

let createdAt = "2026-10-04T00:00:00.000Z"
let secret = Data(repeating: 0x6b, count: 32)

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data("[w04a2b1] \(message)\n".utf8))
}

func sha256(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: Trees

struct Tree {
    var entries: [TransferEntry] = []
    var contents: [String: Data] = [:]

    mutating func dir(_ path: String, _ mode: Int = 0o755) {
        entries.append(TransferEntry(path: path, type: .directory, mode: mode))
    }
    mutating func file(_ path: String, _ data: Data, _ mode: Int = 0o644) {
        entries.append(TransferEntry(path: path, type: .regular, mode: mode,
                                     size: Int64(data.count), sha256: sha256(data)))
        contents[path] = data
    }
    mutating func link(_ path: String, _ target: String) {
        entries.append(TransferEntry(path: path, type: .symlink, mode: 0o777, target: target))
    }

    var digest: String { TransferManifest.digest(entries) }

    func frames() -> [TransferFrame] {
        var frames: [TransferFrame] = []
        var offset: Int64 = 0
        for entry in entries {
            frames.append(.entry(entry))
            guard let data = contents[entry.path] else { continue }
            var start = 0
            while start < data.count {
                let chunk = data[start..<min(start + 65_536, data.count)]
                frames.append(.content(transferOffset: offset, entryOffset: Int64(start),
                                       bytes: Data(chunk)))
                offset += Int64(chunk.count); start += chunk.count
            }
        }
        let bytes = contents.values.reduce(0) { $0 + $1.count }
        frames.append(.manifest(digest: digest, entries: Int64(entries.count), bytes: Int64(bytes)))
        return frames
    }

    static func mixed() -> Tree {
        var tree = Tree()
        tree.dir("d")
        tree.file("d/big.bin", Data((0..<1_200_000).map { UInt8(($0 * 31) % 253) }), 0o640)
        tree.link("d/link", "big.bin")
        tree.file("empty", Data())
        tree.file("名前.txt", Data("unicode".utf8), 0o600)
        tree.dir("ro", 0o555)
        tree.file("ro/f", Data("inside a read-only directory".utf8), 0o444)
        return tree
    }
}

// MARK: Ledger and service

struct Ledger {
    let store: StateStore
    let vmID = "vm-w04a2b1"
    let runID: String

    init(root: URL, runID: String) async throws {
        self.runID = runID
        store = try StateStore(root: root)
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{}".utf8), imageDigest: "sha256:i", runtimeDigest: "sha256:r",
            profileID: "lean", operationID: "create", createdAt: createdAt))
        _ = try await store.completeCreation(vmID: vmID, operationID: "create", completedAt: createdAt)
        _ = try await store.beginAdmittedRun(RunCreation(
            id: runID, vmID: vmID, operationID: "start", ownerInstanceID: "worker",
            ownerPID: 1, ownerStartIdentity: "1:1", createdAt: createdAt, leases: [],
            reservations: [
                RunReservation(id: "m", kind: .guestMemory, bytes: 1),
                RunReservation(id: "o", kind: .hostOverhead, bytes: 1),
                RunReservation(id: "g", kind: .diskGrowth, bytes: 1),
            ]),
            capacity: AdmissionCapacity(
                physicalMemoryBytes: 10, memoryReserveBytes: 0, filesystemCapacityBytes: 10,
                filesystemAvailableBytes: 10, diskReserveBytes: 0))
        _ = try await store.markRunReady(runID: runID, ownerInstanceID: "worker", completedAt: createdAt)
    }

    func body(_ direction: String, _ path: String, replacement: String = "fail-if-exists") -> Data {
        Data("""
        {"runId":"\(runID)","direction":"\(direction)","guestPath":"\(path)",
         "limits":{"maxEntries":100,"maxTotalBytes":16777216,"maxEntryBytes":16777216},
         "replacement":"\(replacement)"}
        """.utf8)
    }
}

/// A worker stream server with a transfer endpoint, plus a client opener.
struct Relay {
    let socketRoot: URL
    let listener: Int32
    let accept: Task<Void, Never>
    let opener: WorkerTransferChannelOpener

    init(runID: String, backend: any GuestTransferBackend) throws {
        socketRoot = URL(fileURLWithPath: "/tmp/kt-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(
            at: socketRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let socket = socketRoot.appendingPathComponent("stream.sock")
        listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
        let authenticator = try ReconnectAuthenticator(secret: secret, runID: runID)
        let hub = try ExecutionStreamHub(runID: runID)
        let server = try WorkerStreamServer(
            inheritedListener: listener,
            endpoint: WorkerStreamEndpoint(runID: runID, workerInstanceID: "worker-w04a2b1",
                                           authenticator: authenticator, hub: hub),
            hub: hub,
            transfers: WorkerTransferEndpoint(runID: runID, workerInstanceID: "worker-w04a2b1",
                                              authenticator: authenticator, backend: backend))
        accept = Task.detached { while !Task.isCancelled { try? await server.serveOne() } }
        opener = WorkerTransferChannelOpener { _, _ in
            WorkerTransferTarget(streamSocket: socket, reconnectSecret: secret, runID: runID,
                                 workerInstanceID: "worker-w04a2b1")
        }
    }

    func stop() {
        accept.cancel(); close(listener)
        try? FileManager.default.removeItem(at: socketRoot)
    }
}

/// The worker admits four transfers at a time and releases a slot only once
/// the previous agent has exited, so a back-to-back attach may be refused.
func retrying<T>(_ body: () async throws -> T) async throws -> T {
    var last: Error?
    for _ in 0..<50 {
        do { return try await body() } catch { last = error }
        try await Task.sleep(for: .milliseconds(200))
    }
    throw last!
}

private func waitTerminal(_ service: FileTransferService, _ id: String) async throws -> FileTransferRecord {
    for _ in 0..<1_200 {
        let record = try await service.status(id: id)
        if record.state.isTerminal { return record }
        try await Task.sleep(for: .milliseconds(25))
    }
    return try await service.status(id: id)
}

private func sendTree(_ service: FileTransferService, _ ledger: Ledger, _ tree: Tree,
                      to path: String, replacement: String = "fail-if-exists") async throws
    -> FileTransferRecord {
    let id = try await service.create(
        vmID: ledger.vmID, body: ledger.body("to-guest", path, replacement: replacement),
        idempotencyKey: nil).transfer.id
    _ = try await retrying { try await service.openToGuest(id: id, runID: ledger.runID) }
    // A push fails once the transfer has failed; the ledger then holds the outcome.
    for frame in tree.frames() {
        do { try await service.pushToGuest(id: id, frame: frame) } catch { break }
    }
    return try await waitTerminal(service, id)
}

/// Receives a from-guest tree; returns the record, the manifest and the contents.
private func receiveTree(_ service: FileTransferService, _ ledger: Ledger, from path: String)
    async throws -> (FileTransferRecord, String?, Tree, String?) {
    let id = try await service.create(
        vmID: ledger.vmID, body: ledger.body("from-guest", path), idempotencyKey: nil).transfer.id
    try await retrying { try await service.openFromGuest(id: id, runID: ledger.runID) }
    var tree = Tree()
    var manifest: String?
    var open: String?
    while manifest == nil {
        let frame: TransferFrame
        do { frame = try await service.nextFromGuest(id: id) } catch {
            let record = try await service.status(id: id)
            return (record, nil, tree, record.errorCode)
        }
        switch frame {
        case .entry(let entry):
            tree.entries.append(entry)
            if entry.type == .regular { tree.contents[entry.path] = Data(); open = entry.path }
        case .content(let offset, _, let bytes):
            if let open { tree.contents[open, default: Data()].append(bytes) }
            try await service.acknowledgeFromGuest(
                id: id, frame: .ack(bytes: offset + Int64(bytes.count),
                                    entries: Int64(tree.entries.count)))
        case .manifest(let digest, _, _):
            manifest = digest
        default:
            break
        }
    }
    try await service.acknowledgeFromGuest(id: id, frame: .manifestAck(digest: manifest!))
    return (try await service.status(id: id), manifest, tree, nil)
}

/// Sends raw frames to the agent, bypassing the manager's shadow validation,
/// and returns the agent's first error code.
private func rawAgentError(_ relay: Relay, _ service: FileTransferService, _ ledger: Ledger,
                           path: String, frames: [TransferFrame]) async throws -> String? {
    let record = try await service.create(
        vmID: ledger.vmID, body: ledger.body("to-guest", path), idempotencyKey: nil).transfer
    let channel = try await retrying { try await relay.opener.open(record) }
    defer { Task { await channel.close() } }
    for frame in frames { try? await channel.send(frame) }
    for _ in 0..<64 {
        guard let reply = try? await channel.receive() else { return nil }
        if case .error(let code) = reply { return code }
    }
    return nil
}

// MARK: Host mode: the real agent binaries as host processes

/// Runs the agent as a host process with a directory standing in for the
/// guest root; used to drive real agent faults through the production relay.
struct HostAgentBackend: GuestTransferBackend {
    let binary: String
    let root: String
    let environment: [String: String]
    /// Process identifiers of started agents, for fault orchestration.
    var started: StartedAgents? = nil

    private func mapped(_ arguments: [String]) -> [String] {
        var values = arguments
        if values.count > 1 { values[1] = root + values[1] }
        if values.first == "receive", values.count == 8 { values[7] = root + values[7] }
        if values.first == "recover", values.count == 4 { values[3] = root + values[3] }
        return values
    }

    func startTransferAgent(arguments: [String]) async throws -> any GuestTransferProcess {
        let process = try HostAgentProcess(binary: binary, arguments: mapped(arguments),
                                           environment: environment)
        started?.append(process.pid)
        return process
    }

    func runTransferAgent(arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = mapped(arguments)
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func readTransferRecord(transferID: String) async throws -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath:
            "\(root)\(WorkerTransferEndpoint.stateDirectory)/\(transferID).committed"))
    }
}

final class HostAgentProcess: GuestTransferProcess, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let chunks: AsyncStream<Data>
    private let lock = NSLock()
    private var iterator: AsyncStream<Data>.Iterator

    init(binary: String, arguments: [String], environment: [String: String]) throws {
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        chunks = stream; iterator = stream.makeAsyncIterator()
        let reader = output.fileHandleForReading
        try process.run()
        Thread.detachNewThread {
            while true {
                let data = reader.availableData
                if data.isEmpty { continuation.finish(); return }
                continuation.yield(data)
            }
        }
    }

    func write(_ data: Data) async throws { try input.fileHandleForWriting.write(contentsOf: data) }
    func closeInput() async { try? input.fileHandleForWriting.close() }
    func read() async throws -> Data? {
        var copy = lock.withLock { iterator }
        let value = await copy.next()
        lock.withLock { iterator = copy }
        return value
    }
    var pid: Int32 { process.processIdentifier }
    func kill() async { Darwin.kill(process.processIdentifier, SIGKILL) }
    func wait() async -> Int32? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [process] in
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
    }
}

func snapshot(_ path: String) -> [String: String]? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    var result: [String: String] = [:]
    let enumerator = FileManager.default.enumerator(atPath: path)
    while let item = enumerator?.nextObject() as? String {
        let full = path + "/" + item
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: full) {
            result[item] = "link:" + target
        } else if let data = FileManager.default.contents(atPath: full) {
            result[item] = sha256(data)
        } else {
            result[item] = "dir"
        }
    }
    return result
}

func stagings(_ parent: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [])
        .filter { $0.hasPrefix(".koala-transfer-") }
}

private func runHost(output: URL, agent: String, faultAgent: String) async throws -> [CaseResult] {
    var results: [CaseResult] = []
    let tree = Tree.mixed()
    for (name, fault, binary) in [("host-relay-round-trip", "", agent),
                                  ("host-kill-after-record", "after-record", faultAgent),
                                  ("host-kill-after-publish", "after-publish", faultAgent),
                                  ("host-kill-entry-created", "entry-created", faultAgent)] {
        let root = output.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: root + "/work/pre", withIntermediateDirectories: true)
        try Data("old content".utf8).write(to: URL(fileURLWithPath: root + "/work/pre/old.txt"))
        let runID = UUID().uuidString.lowercased()
        let ledger = try await Ledger(root: URL(fileURLWithPath: root + "/state"), runID: runID)
        let backend = HostAgentBackend(binary: binary, root: root,
                                       environment: fault.isEmpty ? [:] : ["KOALA_TRANSFER_FAULT": fault])
        let relay = try Relay(runID: runID, backend: backend)
        defer { relay.stop() }
        let service = FileTransferService(store: ledger.store, channels: relay.opener)
        let before = snapshot(root + "/work/pre")
        let record = try await sendTree(service, ledger, tree, to: "/work/pre", replacement: "replace")
        let after = snapshot(root + "/work/pre")
        let expected = Dictionary(uniqueKeysWithValues: tree.entries.map { entry -> (String, String) in
            switch entry.type {
            case .directory: (entry.path, "dir")
            case .regular: (entry.path, entry.sha256!)
            case .symlink: (entry.path, "link:" + entry.target!)
            }
        })
        let clean = stagings(root + "/work").isEmpty
        let passed: Bool
        switch fault {
        case "":
            let (back, manifest, received, _) = try await receiveTree(service, ledger, from: "/work/pre")
            passed = record.state == .completed && record.manifestDigest == tree.digest
                && after == expected && back.state == .completed && manifest == tree.digest
                && received.contents == tree.contents && clean
        case "after-record":
            // The record proves the commit although the agent died before acknowledging.
            passed = record.state == .completed && record.manifestDigest == tree.digest
                && after == expected && clean
        case "after-publish":
            // Published without a record: `recover` finds the prepared tree
            // at the destination, so status agrees with the filesystem.
            passed = record.state == .completed && record.manifestDigest == tree.digest
                && after == expected && clean
        default:
            passed = record.state == .failed && record.errorCode == "TRANSFER_AGENT_LOST"
                && after == before && clean
        }
        results.append(CaseResult(name: name, passed: passed, detail:
            "state=\(record.state.rawValue) error=\(record.errorCode ?? "-") clean=\(clean) " +
            "published=\(after == expected) preserved=\(after == before)"))
    }
    return results
}

// MARK: Lean mode: a real VM

struct LeanGuest {
    let worker: ProductionVZWorker
    let backend: ContainerizationVZBackend
    let runID: String

    static func filesystem(_ url: URL, files: [(String, URL)]) throws {
        let formatter = try EXT4.Formatter(
            FilePath(url.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        for (path, source) in files {
            let stream = InputStream(data: try Data(contentsOf: source)); stream.open()
            defer { stream.close() }
            try formatter.create(path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        }
        try formatter.close()
        guard chmod(url.path, 0o600) == 0 else { throw FixtureError.invalid("chmod \(url.path)") }
    }

    /// Environment layout: helpers in the writable layer. Job layout
    /// (`busybox` given): helpers only on a read-only control filesystem at
    /// `/run/koala-control`.
    static func boot(output: URL, f02: URL, execStatus: URL, agent: URL,
                     busybox: URL? = nil, name: String = "lean") async throws -> LeanGuest {
        let root = output.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let initial = f02.appendingPathComponent("init.ext4")
        let writable = root.appendingPathComponent("writable.ext4")
        var control: URL?
        if let busybox {
            try filesystem(writable, files: [])
            let path = root.appendingPathComponent("control.ext4")
            try filesystem(path, files: [
                ("/bin/busybox", busybox), ("/bin/sh", busybox),
                ("/usr/local/sbin/koala-exec-status", execStatus),
                ("/usr/local/sbin/koala-transfer", agent),
            ])
            control = path
        } else {
            try filesystem(writable, files: [
                ("/diff/usr/local/sbin/koala-exec-status", execStatus),
                ("/diff/usr/local/sbin/koala-transfer", agent),
            ])
        }
        let kernel = f02.appendingPathComponent("vmlinux.container")
        let base = f02.appendingPathComponent("base.ext4")
        let digest = "sha256:" + String(repeating: "e", count: 64)
        let plan = WorkerLaunchPlan(
            profile: .lean, runtimeDigest: digest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: base.path, rootFilesystemIdentity: try .capture(path: base.path),
            controlFilesystemPath: control?.path,
            controlFilesystemIdentity: try control.map { try .capture(path: $0.path) },
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: 1, memoryMiB: 512, bootTimeoutSeconds: 30)
        let runID = UUID().uuidString.lowercased()
        let bootstrap = WorkerBootstrap(
            vmId: "vm-w04a2b1", runId: runID, workerInstanceId: "worker-w04a2b1",
            specGeneration: 1, runtimeDigest: digest,
            descriptors: [
                "bootstrap-manifest": 3, "auth-secret": 4, "control-listener": 5,
                "serial-output": 6, "event-output": 7, "execution-listener": 8,
                "stream-listener": 9,
            ])
        let backend = ContainerizationVZBackend()
        let worker = try ProductionVZWorker(
            bootstrap: bootstrap, plan: plan,
            journalURL: root.appendingPathComponent("events.jsonl"),
            backend: backend, executionBackend: backend)
        _ = try await worker.start()
        return LeanGuest(worker: worker, backend: backend, runID: runID)
    }

    /// Runs a shell script in the guest and returns its exit code.
    func sh(_ script: String) async throws -> Int32? {
        let spec = WorkerExecutionSpec(argv: ["/bin/sh", "-c", script])
        let id = UUID().uuidString.lowercased()
        let digest = try spec.digest()
        _ = try await worker.executionEngine.start(
            executionID: id, kind: .exec, requestDigest: digest, spec: spec)
        for _ in 0..<600 {
            let status = try await worker.executionEngine.query(executionID: id, requestDigest: digest)
            if status.state == .completed || status.state == .failed { return status.exitCode }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FixtureError.invalid("guest script timed out")
    }

    func noStaging(_ parent: String) async throws -> Bool {
        try await sh("for f in \(parent)/.koala-transfer-*; do " +
                     "if [ -e \"$f\" ] || [ -L \"$f\" ]; then exit 1; fi; done; exit 0") == 0
    }

    func read(_ path: String) async -> String? {
        guard let data = try? await backend.readGuestFile(path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

private func runLean(output: URL, f02: URL, execStatus: URL, agent: URL) async throws -> [CaseResult] {
    diagnostic("lean: booting")
    let guest = try await LeanGuest.boot(output: output, f02: f02, execStatus: execStatus, agent: agent)
    diagnostic("lean: ready")
    let ledger = try await Ledger(root: output.appendingPathComponent("lean/state"), runID: guest.runID)
    guard let transferBackend = guest.worker.transferBackend else {
        throw FixtureError.invalid("worker has no transfer backend")
    }
    let relay = try Relay(runID: guest.runID, backend: transferBackend)
    defer { relay.stop() }
    let service = FileTransferService(store: ledger.store, channels: relay.opener)
    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String) {
        // Guest checks run before the call: `&&` cannot await.
        diagnostic("\(passed ? "PASS" : "FAIL") \(name): \(detail)")
        results.append(CaseResult(name: name, passed: passed, detail: detail))
    }
    guard try await guest.sh("mkdir -p /work/pre && printf 'old content' > /work/pre/old.txt") == 0
    else { throw FixtureError.invalid("guest setup") }

    // A mixed tree into the guest and back out with the identical manifest.
    let tree = Tree.mixed()
    let sent = try await sendTree(service, ledger, tree, to: "/work/in")
    let (back, manifest, received, backError) = try await receiveTree(service, ledger, from: "/work/in")
    let modes = try await guest.sh(
        "[ \"$(stat -c %a /work/in/ro)\" = 555 ] && [ \"$(stat -c %a /work/in/d/big.bin)\" = 640 ] " +
        "&& [ \"$(readlink /work/in/d/link)\" = big.bin ]")
    let clean1 = try await guest.noStaging("/work")
    record("lean-round-trip",
           sent.state == .completed && sent.manifestDigest == tree.digest
               && back.state == .completed && manifest == tree.digest
               && received.contents == tree.contents && modes == 0
               && clean1,
           "sent=\(sent.state.rawValue) back=\(back.state.rawValue) \(backError ?? "") modes=\(modes ?? -1)")

    // A client reconnect resumes at the agent's acknowledged position.
    do {
        let id = try await service.create(
            vmID: ledger.vmID, body: ledger.body("to-guest", "/work/resume"), idempotencyKey: nil)
            .transfer.id
        _ = try await retrying { try await service.openToGuest(id: id, runID: ledger.runID) }
        let frames = tree.frames()
        for frame in frames.prefix(4) { try await service.pushToGuest(id: id, frame: frame) }
        let resume = try await service.openToGuest(id: id, runID: ledger.runID)
        for frame in frames.dropFirst(4) { try await service.pushToGuest(id: id, frame: frame) }
        let done = try await waitTerminal(service, id)
        let (_, again, _, _) = try await receiveTree(service, ledger, from: "/work/resume")
        record("lean-resume", done.state == .completed && again == tree.digest
               && resume.acknowledgedBytes == 131_072,
               "resumed at \(resume.acknowledgedBytes) state=\(done.state.rawValue)")
    }

    // The agent itself refuses substitution and traversal sent past the manager's shadow.
    var substituted = Tree()
    substituted.file("f", Data("hello".utf8))
    let substitution = try await rawAgentError(relay, service, ledger, path: "/work/sub", frames: [
        substituted.frames()[0],
        .content(transferOffset: 0, entryOffset: 0, bytes: Data("jello".utf8)),
    ])
    let subAbsent = try await guest.sh("[ ! -e /work/sub ]") == 0
    let clean2 = try await guest.noStaging("/work")
    record("lean-agent-substitution",
           substitution == "TRANSFER_CHECKSUM" && subAbsent && clean2,
           "error=\(substitution ?? "-") absent=\(subAbsent)")
    let traversal = try await rawAgentError(relay, service, ledger, path: "/work/trav", frames: [
        .entry(TransferEntry(path: "../escape", type: .directory, mode: 0o755)),
    ])
    let travAbsent = try await guest.sh("[ ! -e /work/escape ] && [ ! -e /work/trav ]") == 0
    let clean3 = try await guest.noStaging("/work")
    record("lean-agent-traversal",
           traversal == "TRANSFER_INVALID_PATH" && travAbsent && clean3,
           "error=\(traversal ?? "-") absent=\(travAbsent)")

    // Cancel and agent death leave a preexisting destination intact and no staging.
    do {
        let id = try await service.create(
            vmID: ledger.vmID, body: ledger.body("to-guest", "/work/pre", replacement: "replace"),
            idempotencyKey: nil).transfer.id
        _ = try await retrying { try await service.openToGuest(id: id, runID: ledger.runID) }
        for frame in tree.frames().prefix(4) { try await service.pushToGuest(id: id, frame: frame) }
        let cancelled = try await service.cancel(id: id)
        try await Task.sleep(for: .seconds(2))
        let old = await guest.read("/work/pre/old.txt")
        let clean4 = try await guest.noStaging("/work")
        record("lean-cancel-preserves",
               cancelled.state == .cancelled && old == "old content"
                   && clean4,
               "state=\(cancelled.state.rawValue) old=\(old ?? "-")")
    }
    do {
        let id = try await service.create(
            vmID: ledger.vmID, body: ledger.body("to-guest", "/work/pre", replacement: "replace"),
            idempotencyKey: nil).transfer.id
        _ = try await retrying { try await service.openToGuest(id: id, runID: ledger.runID) }
        for frame in tree.frames().prefix(4) { try await service.pushToGuest(id: id, frame: frame) }
        let killed = try await guest.sh(
            "n=0; for p in /proc/[0-9]*; do c=''; read -r c < \"$p/comm\" 2>/dev/null; " +
            "if [ \"$c\" = koala-transfer ]; then kill -9 \"${p#/proc/}\" && n=$((n+1)); fi; done; " +
            "[ \"$n\" -ge 1 ]")
        let failed = try await waitTerminal(service, id)
        let old = await guest.read("/work/pre/old.txt")
        let clean5 = try await guest.noStaging("/work")
        record("lean-agent-death",
               killed == 0 && failed.state == .failed && failed.errorCode == "TRANSFER_AGENT_LOST"
                   && old == "old content" && clean5,
               "killed=\(killed ?? -1) state=\(failed.state.rawValue) " +
               "error=\(failed.errorCode ?? "-") old=\(old ?? "-")")
    }

    // From-guest refuses special files at the agent.
    let fifo = try await guest.sh("mkdir -p /work/fifo-src && mkfifo /work/fifo-src/p")
    if fifo == 0 {
        let (fifoRecord, _, _, fifoError) = try await receiveTree(service, ledger, from: "/work/fifo-src")
        record("lean-from-guest-fifo",
               fifoRecord.state == .failed && fifoError == "TRANSFER_INVALID_ENTRY",
               "state=\(fifoRecord.state.rawValue) error=\(fifoError ?? "-")")
    } else {
        record("lean-from-guest-fifo", false, "mkfifo unavailable in the guest")
    }
    let (devRecord, _, _, devError) = try await receiveTree(service, ledger, from: "/dev")
    record("lean-from-guest-devices",
           devRecord.state == .failed && devError == "TRANSFER_INVALID_ENTRY",
           "state=\(devRecord.state.rawValue) error=\(devError ?? "-")")

    let stopped = await guest.worker.stop(force: false, graceSeconds: 20)
    record("lean-worker-stopped", stopped.confirmed, "confirmed=\(stopped.confirmed)")
    return results
}

// MARK: Job mode: the client API over a real LocalAPIServer

private func runJob(output: URL, f02: URL, execStatus: URL, agent: URL,
                    busybox: URL) async throws -> [CaseResult] {
    diagnostic("job: booting")
    let guest = try await LeanGuest.boot(output: output, f02: f02, execStatus: execStatus,
                                         agent: agent, busybox: busybox, name: "job")
    diagnostic("job: ready")
    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String) {
        diagnostic("\(passed ? "PASS" : "FAIL") \(name): \(detail)")
        results.append(CaseResult(name: name, passed: passed, detail: detail))
    }
    let helper = try await guest.sh(
        "[ ! -e /usr/local/sbin/koala-transfer ] && [ -x /run/koala-control/usr/local/sbin/koala-transfer ]")
    record("job-control-helper", helper == 0, "control-only helper check=\(helper ?? -1)")

    let ledger = try await Ledger(root: output.appendingPathComponent("job/state"), runID: guest.runID)
    guard let transferBackend = guest.worker.transferBackend else {
        throw FixtureError.invalid("worker has no transfer backend")
    }
    let relay = try Relay(runID: guest.runID, backend: transferBackend)
    defer { relay.stop() }
    let server = FileTransferServer(store: ledger.store, channels: relay.opener)

    // A transfer left streaming by a previous manager is failed at startup.
    let interrupted = try await server.service.create(
        vmID: ledger.vmID, body: ledger.body("to-guest", "/work/lost"), idempotencyKey: nil).transfer.id
    _ = try await ledger.store.advanceFileTransfer(
        id: interrupted, state: .streaming, acknowledgedBytes: 0, acknowledgedEntries: 0,
        at: createdAt)
    let recovered = try await server.recover()

    let apiSocket = relay.socketRoot.appendingPathComponent("api.sock")
    var api = LocalAPIServer(
        socketURL: apiSocket, router: APIRouter(routes: server.routes),
        webSockets: RoutingWebSocketAttacher(["v1/file-transfers": server.streams]))
    try api.start()
    defer { api.stop() }
    let lost = try httpRequest(apiSocket, method: "GET", path: "/v1/file-transfers/\(interrupted)")
    record("job-startup-recovery",
           recovered.map(\.id) == [interrupted] && lost.json["state"] as? String == "failed"
               && lost.json["errorCode"] as? String == "TRANSFER_INTERRUPTED",
           "recovered=\(recovered.count) state=\(lost.json["state"] ?? "-")")

    _ = try await guest.sh("mkdir -p /work")
    let tree = Tree.mixed()
    let frames = tree.frames()
    func wire(_ frame: TransferFrame, _ socket: RawWebSocket) throws {
        if case .content = frame { try socket.sendBinary(frame.encodedContent()!) }
        else { try socket.sendText(try frame.encodedMetadata()!) }
    }
    func create(_ direction: String, _ path: String) throws -> (HTTPResult, String) {
        let created = try httpRequest(apiSocket, method: "POST",
                                      path: "/v1/vms/\(ledger.vmID)/file-transfers",
                                      body: ledger.body(direction, path))
        return (created, created.json["transferId"] as? String ?? "")
    }
    func streamPath(_ id: String, run: String? = nil) -> String {
        "/v1/file-transfers/\(id)/stream?runId=\(run ?? ledger.runID)"
    }

    // Create, attach, disconnect mid-file, reattach at the resume point, finish.
    let (created, toGuest) = try create("to-guest", "/work/api-in")
    var negatives: [String] = []
    if case .failure(let r) = try RawWebSocket.open(apiSocket, path: streamPath(toGuest, run: "other")) {
        negatives.append("\(r.status) \(r.errorCode ?? "-")")
    }
    if case .failure(let r) = try RawWebSocket.open(apiSocket, path: streamPath(UUID().uuidString.lowercased())) {
        negatives.append("\(r.status) \(r.errorCode ?? "-")")
    }
    if case .failure(let r) = try RawWebSocket.open(apiSocket, path: streamPath(toGuest) + "&cursor=1") {
        negatives.append("\(r.status) \(r.errorCode ?? "-")")
    }
    guard case .success(let first) = try RawWebSocket.open(apiSocket, path: streamPath(toGuest)) else {
        throw FixtureError.invalid("to-guest attach refused")
    }
    let attached = try first.receiveText(until: ["attached"]).last ?? [:]
    for frame in frames.prefix(4) { try wire(frame, first) }
    _ = try first.receiveText(until: ["ack"])
    if case .failure(let r) = try RawWebSocket.open(apiSocket, path: streamPath(toGuest)) {
        negatives.append("\(r.status) \(r.errorCode ?? "-")")
    }
    try await Task.sleep(for: .milliseconds(300))
    var resumedAt: Int?
    var openPath: String?
    var outcome: [[String: Any]] = []
    do {
        let firstDescriptor = first.descriptor
        _ = shutdown(firstDescriptor, SHUT_RDWR)
        try await Task.sleep(for: .milliseconds(500))
        let reopened = try retryingOpen(apiSocket, streamPath(toGuest))
        guard case .success(let second) = reopened else {
            if case .failure(let r) = reopened {
                throw FixtureError.invalid("reattach refused \(r.status) \(r.errorCode ?? "-")")
            }
            throw FixtureError.invalid("reattach refused")
        }
        let resumed = try second.receiveText(until: ["attached"]).last ?? [:]
        resumedAt = resumed["openEntryOffset"] as? Int
        openPath = resumed["openEntryPath"] as? String
        for frame in frames.dropFirst(4) { try wire(frame, second) }
        outcome = try second.receiveText(until: ["completed", "error"])
    }
    let status = try httpRequest(apiSocket, method: "GET", path: "/v1/file-transfers/\(toGuest)")
    record("job-api-to-guest-resume",
           created.status == 202 && attached["kind"] as? String == "attached"
               && resumedAt == 131_072 && openPath == "d/big.bin"
               && outcome.last?["kind"] as? String == "completed"
               && outcome.last?["manifestDigest"] as? String == tree.digest
               && status.json["state"] as? String == "completed",
           "created=\(created.status) resumed=\(resumedAt ?? -1) at=\(openPath ?? "-") " +
           "outcome=\(outcome.last?["kind"] ?? "-") state=\(status.json["state"] ?? "-")")
    record("job-api-attach-refusals",
           negatives == ["409 STALE_RUN", "404 NOT_FOUND", "400 INVALID_ARGUMENT", "409 TRANSFER_ATTACHED"],
           negatives.joined(separator: ", "))

    // From the guest over the client stream, with acknowledgements.
    let (_, fromGuest) = try create("from-guest", "/work/api-in")
    guard case .success(let pull) = try retryingOpen(apiSocket, streamPath(fromGuest)) else {
        throw FixtureError.invalid("from-guest attach refused")
    }
    var back = Tree()
    var current: String?
    var manifest: String?
    var offset = 0
    while manifest == nil {
        let frame = try pull.receive()
        if frame.opcode == 2 {
            let data = frame.payload
            if let current { back.contents[current, default: Data()].append(data.dropFirst(16)) }
            offset += data.count - 16
            try pull.sendText(try TransferFrame.ack(bytes: Int64(offset),
                                                    entries: Int64(back.entries.count)).encodedMetadata()!)
        } else if frame.opcode == 1 {
            // `attached`, `ack` and outcome frames are not W04A1 frames.
            guard let decoded = try? TransferFrame.decodeMetadata(frame.payload) else { continue }
            switch decoded {
            case .entry(let entry):
                back.entries.append(entry)
                if entry.type == .regular { current = entry.path; back.contents[entry.path] = Data() }
            case .manifest(let digest, _, _):
                manifest = digest
            default: break
            }
        } else if frame.opcode == 8 { break }
    }
    try pull.sendText(try TransferFrame.manifestAck(digest: manifest ?? "").encodedMetadata()!)
    let pulled = try pull.receiveText(until: ["completed", "error"])
    record("job-api-from-guest",
           manifest == tree.digest && back.contents == tree.contents
               && pulled.last?["kind"] as? String == "completed",
           "manifest=\(manifest == tree.digest) outcome=\(pulled.last?["kind"] ?? "-")")

    // A burst three times the 4 MiB credit window: the stream is backpressured, not closed.
    var large = Tree()
    large.file("large.bin", Data((0..<(12 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
    let (_, bulk) = try create("to-guest", "/work/api-large")
    guard case .success(let push) = try retryingOpen(apiSocket, streamPath(bulk)) else {
        throw FixtureError.invalid("large attach refused")
    }
    _ = try push.receiveText(until: ["attached"])
    let started = Date()
    for frame in large.frames() { try wire(frame, push) }
    let bulkOutcome = try push.receiveText(until: ["completed", "error"])
    let seconds = Date().timeIntervalSince(started)
    let size = try await guest.sh("[ \"$(wc -c < /work/api-large/large.bin)\" -eq \(12 << 20) ]")
    record("job-api-backpressure",
           bulkOutcome.last?["kind"] as? String == "completed"
               && bulkOutcome.last?["manifestDigest"] as? String == large.digest && size == 0,
           "outcome=\(bulkOutcome.last?["kind"] ?? "-") size-check=\(size ?? -1) " +
           String(format: "seconds=%.1f", seconds))

    var terminal = "-"
    if case .failure(let r) = try RawWebSocket.open(apiSocket, path: streamPath(toGuest)) {
        terminal = "\(r.status) \(r.errorCode ?? "-")"
    }
    record("job-api-terminal-refused", terminal == "409 TRANSFER_TERMINAL", terminal)

    let stopped = await guest.worker.stop(force: false, graceSeconds: 20)
    record("job-worker-stopped", stopped.confirmed, "confirmed=\(stopped.confirmed)")
    return results
}

/// Reattaches while the previous stream's release or the worker's slot is pending.
func retryingOpen(_ socket: URL, _ path: String) throws -> Result<RawWebSocket, HTTPResult> {
    var last: Result<RawWebSocket, HTTPResult> = .failure(HTTPResult(status: 0, body: Data()))
    for _ in 0..<50 {
        last = try RawWebSocket.open(socket, path: path)
        if case .success = last { return last }
        usleep(200_000)
    }
    return last
}

@main
struct GuestTransferFixture {
    static func main() async {
        // Host-mode agents are pipes: a write after the agent exits must fail, not kill.
        signal(SIGPIPE, SIG_IGN)
        let arguments = CommandLine.arguments
        if arguments.count == 10, arguments[1] == "client" { try? await runClient(Array(arguments.dropFirst())) }
        if arguments.count == 6, arguments[1] == "manager" {
            do {
                try await runManager(state: URL(fileURLWithPath: arguments[2]), runID: arguments[3],
                                     stream: URL(fileURLWithPath: arguments[4]),
                                     api: URL(fileURLWithPath: arguments[5]))
            } catch {
                FileHandle.standardError.write(Data("manager failed: \(error)\n".utf8))
                exit(2)
            }
        }
        do {
            guard arguments.count >= 3 else { throw FixtureError.invalid("usage") }
            let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let cases: [CaseResult]
            switch arguments[1] {
            case "host" where arguments.count == 5:
                cases = try await runHost(output: output, agent: arguments[3], faultAgent: arguments[4])
            case "job" where arguments.count == 7:
                cases = try await runJob(
                    output: output, f02: URL(fileURLWithPath: arguments[3]),
                    execStatus: URL(fileURLWithPath: arguments[4]),
                    agent: URL(fileURLWithPath: arguments[5]),
                    busybox: URL(fileURLWithPath: arguments[6]))
            case "restart" where arguments.count == 5:
                cases = try await runRestart(output: output, agent: arguments[3],
                                             faultAgent: arguments[4])
            case "copy" where arguments.count == 8:
                cases = try await runCopy(
                    output: output, f02: URL(fileURLWithPath: arguments[3]),
                    f08: URL(fileURLWithPath: arguments[4]),
                    execStatus: URL(fileURLWithPath: arguments[5]),
                    agent: URL(fileURLWithPath: arguments[6]),
                    hostHelper: URL(fileURLWithPath: arguments[7]))
            case "lean" where arguments.count == 6:
                cases = try await runLean(
                    output: output, f02: URL(fileURLWithPath: arguments[3]),
                    execStatus: URL(fileURLWithPath: arguments[4]),
                    agent: URL(fileURLWithPath: arguments[5]))
            default:
                throw FixtureError.invalid("usage")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(Report(mode: arguments[1], cases: cases))
                .write(to: output.appendingPathComponent("\(arguments[1])-report.json"))
            for item in cases { print("\(item.passed ? "PASS" : "FAIL") \(item.name): \(item.detail)") }
            exit(cases.allSatisfy(\.passed) ? 0 : 1)
        } catch {
            FileHandle.standardError.write(Data("guest transfer fixture failed: \(error)\n".utf8))
            exit(2)
        }
    }
}
