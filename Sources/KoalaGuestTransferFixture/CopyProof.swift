import CryptoKit
import Darwin
import Foundation
import KoalaAPI
@_spi(Testing) import KoalaCore
import KoalaTransfer
@_spi(Testing) import KoalaWorker
import SystemPackage

// W04B2B: real lean and full guests, a manager process, and a client using
// SafeHostTransfer over the WebSocket API. An independent host walker
// records every host area before and after each case.

// MARK: Host walker

/// A no-follow description of `path`: for every entry (the root as ".")
/// its kind, permission bits, link count, link target or SHA-256, and —
/// with `identities` — its device and inode.
func walk(_ path: String, identities: Bool = true) -> [String: String]? {
    var root = stat()
    guard lstat(path, &root) == 0 else { return nil }
    var result: [String: String] = [:]
    func describe(_ full: String, as key: String) {
        var info = stat()
        guard lstat(full, &info) == 0 else { result[key] = "vanished"; return }
        let identity = identities ? "\(info.st_dev):\(info.st_ino):" : ""
        let mode = String(info.st_mode & 0o7777, radix: 8)
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            result[key] = identity + "link:" +
                ((try? FileManager.default.destinationOfSymbolicLink(atPath: full)) ?? "?")
        case S_IFDIR:
            result[key] = identity + "dir:" + mode
        case S_IFREG:
            let data = FileManager.default.contents(atPath: full) ?? Data()
            result[key] = identity + "file:\(mode):\(info.st_nlink):" + sha256(data)
        default:
            result[key] = identity + "other:" + String(info.st_mode, radix: 8)
        }
    }
    describe(path, as: ".")
    if root.st_mode & S_IFMT == S_IFDIR, let items = FileManager.default.enumerator(atPath: path) {
        while let item = items.nextObject() as? String { describe(path + "/" + item, as: item) }
    }
    return result
}

/// A copy's content: the walk without identities or the root entry.
func content(_ path: String) -> [String: String]? {
    walk(path, identities: false).map { $0.filter { $0.key != "." } }
}

func hostStagings(_ parent: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [])
        .filter { $0.hasPrefix(".koala-transfer-") }
}

/// The supported tree: nested and read-only directories, empty, Unicode and
/// multi-MiB binary files, restrictive modes and a relative link.
func makeHostSource(_ path: String) throws {
    let manager = FileManager.default
    try manager.createDirectory(atPath: path + "/d/e/deep", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: path + "/ro", withIntermediateDirectories: true)
    try Data((0..<(3 << 20) + 12_345).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })
        .write(to: URL(fileURLWithPath: path + "/d/big.bin"))
    try Data().write(to: URL(fileURLWithPath: path + "/empty"))
    try Data("unicode".utf8).write(to: URL(fileURLWithPath: path + "/名前.txt"))
    try Data("deep".utf8).write(to: URL(fileURLWithPath: path + "/d/e/deep/x"))
    try Data("inside a read-only directory".utf8).write(to: URL(fileURLWithPath: path + "/ro/f"))
    try manager.createSymbolicLink(atPath: path + "/d/link", withDestinationPath: "big.bin")
    for (item, mode) in [("", 0o755), ("/d", 0o755), ("/d/e", 0o750), ("/d/e/deep", 0o700),
                         ("/d/big.bin", 0o640), ("/empty", 0o644), ("/名前.txt", 0o600),
                         ("/d/e/deep/x", 0o755), ("/ro/f", 0o444), ("/ro", 0o555)] {
        guard chmod(path + item, mode_t(mode)) == 0 else { throw FixtureError.invalid("chmod") }
    }
}

// MARK: Client

/// The developer-facing client: `SafeHostTransfer` on the host, the manager's
/// WebSocket API on the other side.
struct CopyClient: Sendable {
    let api: URL
    let vmID: String
    let runID: String
    let safe: SafeHostTransfer
    /// Pause between frames, widening the window for kill cases.
    var pace: Duration? = nil
    /// Called with the number of frames moved so far.
    var progress: (@Sendable (Int) -> Void)? = nil
    /// Called with a newly created transfer's identifier.
    var created: (@Sendable (String) -> Void)? = nil

    struct Outcome: Sendable {
        let id: String
        let kind: String
        let code: String?
        let digest: String?
        /// The host helper's own refusal, if any.
        let local: String?
    }

    func create(_ direction: String, _ guestPath: String, _ replacement: String) throws -> String {
        let body = Data("""
        {"runId":"\(runID)","direction":"\(direction)","guestPath":"\(guestPath)",
         "limits":{"maxEntries":1000,"maxTotalBytes":67108864,"maxEntryBytes":67108864},
         "replacement":"\(replacement)"}
        """.utf8)
        let created = try httpRequest(api, method: "POST", path: "/v1/vms/\(vmID)/file-transfers",
                                      body: body)
        guard created.status == 202, let id = created.json["transferId"] as? String else {
            throw FixtureError.invalid("create \(created.status) \(created.errorCode ?? "-")")
        }
        self.created?(id)
        return id
    }

    func status(_ id: String) throws -> [String: Any] {
        try httpRequest(api, method: "GET", path: "/v1/file-transfers/\(id)").json
    }

    func attach(_ id: String) throws -> (RawWebSocket, [String: Any]) {
        switch try retryingOpen(api, "/v1/file-transfers/\(id)/stream?runId=\(runID)") {
        case .success(let socket):
            return (socket, try socket.receiveText(until: ["attached"]).last ?? [:])
        case .failure(let rejected):
            throw FixtureError.invalid("attach \(rejected.status) \(rejected.errorCode ?? "-")")
        }
    }

    private func wire(_ frame: TransferFrame, _ socket: RawWebSocket) throws {
        if case .content = frame { try socket.sendBinary(frame.encodedContent()!) }
        else { try socket.sendText(try frame.encodedMetadata()!) }
    }

    private func outcome(_ id: String, _ socket: RawWebSocket?, local: String?) throws -> Outcome {
        var last = (try? socket?.receiveText(until: ["completed", "error"]).last) ?? nil
        if last == nil || local != nil {
            // The stream may have ended first; the ledger holds the outcome.
            for _ in 0..<200 {
                let record = try status(id)
                if ["completed", "failed", "cancelled"].contains(record["state"] as? String ?? "") {
                    last = ["kind": record["state"] as? String == "completed" ? "completed" : "error",
                            "code": record["errorCode"] as Any,
                            "manifestDigest": record["manifestDigest"] as Any]
                    break
                }
                usleep(50_000)
            }
        }
        return Outcome(id: id, kind: last?["kind"] as? String ?? "-", code: last?["code"] as? String,
                       digest: last?["manifestDigest"] as? String, local: local)
    }

    /// Host → guest. A source the helper refuses is cancelled on the server.
    func push(_ source: String, to guestPath: String, replacement: String = "fail-if-exists",
              existing: String? = nil) async throws -> Outcome {
        let id = try existing ?? create("to-guest", guestPath, replacement)
        let (socket, attached) = try attach(id)
        let skipEntries = attached["acknowledgedEntries"] as? Int ?? 0
        let skipBytes = Int64(attached["acknowledgedBytes"] as? Int ?? 0)
        var entries = 0, frames = 0
        do {
            for try await frame in try safe.send(from: source, limits: limits,
                                                 transferID: UUID().uuidString.lowercased()) {
                // A resumed stream continues exactly at the receiver's position.
                switch frame {
                case .entry:
                    entries += 1
                    if entries <= skipEntries { continue }
                    try wire(frame, socket)
                case .content(let offset, let entryOffset, let bytes):
                    let end = offset + Int64(bytes.count)
                    if end <= skipBytes { continue }
                    if offset < skipBytes {
                        let skip = Int(skipBytes - offset)
                        try wire(.content(transferOffset: skipBytes, entryOffset: entryOffset + Int64(skip),
                                          bytes: Data(bytes.dropFirst(skip))), socket)
                    } else {
                        try wire(frame, socket)
                    }
                default:
                    try wire(frame, socket)
                }
                frames += 1
                progress?(frames)
                if let pace { try await Task.sleep(for: pace) }
            }
        } catch let error as SafeHostTransferError {
            guard case .refused(let code) = error else { throw error }
            _ = try httpRequest(api, method: "POST", path: "/v1/file-transfers/\(id)/cancel")
            return try outcome(id, nil, local: code)
        }
        return try outcome(id, socket, local: nil)
    }

    /// Guest → host, materialized by the host helper at `destination`.
    func pull(_ guestPath: String, into destination: String,
              replacement: FileTransferReplacement = .failIfExists,
              beforeCommit: (() throws -> Void)? = nil) async throws -> Outcome {
        let id = try create("from-guest", guestPath, "fail-if-exists")
        let (socket, _) = try attach(id)
        let sink = try safe.receive(into: destination, replacement: replacement, limits: limits,
                                    transferID: UUID().uuidString.lowercased())
        var frames = 0
        do {
            while true {
                let message = try socket.receive()
                let frame: TransferFrame
                switch message.opcode {
                case 2: frame = try TransferFrame.decodeContent(message.payload)
                case 1:
                    guard let decoded = try? TransferFrame.decodeMetadata(message.payload) else {
                        // `attached`, `completed` or `error`: not a W04A1 frame.
                        let object = (try? JSONSerialization.jsonObject(with: message.payload))
                            as? [String: Any]
                        if object?["kind"] as? String == "error" {
                            await sink.cancel()
                            return Outcome(id: id, kind: "error", code: object?["code"] as? String,
                                           digest: nil, local: nil)
                        }
                        continue
                    }
                    frame = decoded
                default:
                    await sink.cancel()
                    return try outcome(id, nil, local: "STREAM_CLOSED")
                }
                if case .manifest = frame { try beforeCommit?() }
                let reply = try await sink.accept(frame)
                try socket.sendText(try reply.encodedMetadata()!)
                frames += 1
                progress?(frames)
                if case .manifestAck = reply { return try outcome(id, socket, local: nil) }
                if let pace { try await Task.sleep(for: pace) }
            }
        } catch let error as SafeHostTransferError {
            // The helper refused and removed its staging; leave the stream.
            _ = shutdown(socket.descriptor, SHUT_RDWR)
            if case .refused(let code) = error { return try outcome(id, nil, local: code) }
            return try outcome(id, nil, local: "\(error)")
        } catch {
            await sink.cancel()
            return try outcome(id, nil, local: "\(error)")
        }
    }

    let limits = FileTransferLimits(maxEntries: 1000, maxTotalBytes: 64 << 20,
                                    maxEntryBytes: 64 << 20)
}

// MARK: Client child process

/// `client push|pull API VM RUN HELPER STATE SOURCE|GUEST GUEST|DEST`: a
/// slow client that prints `streaming <id>` once frames flow, for kill cases.
func runClient(_ arguments: [String]) async throws -> Never {
    let safe = SafeHostTransfer(helper: URL(fileURLWithPath: arguments[5]),
                                stateDirectory: URL(fileURLWithPath: arguments[6]))
    var client = CopyClient(api: URL(fileURLWithPath: arguments[2]), vmID: arguments[3],
                            runID: arguments[4], safe: safe, pace: .milliseconds(40))
    client.progress = { frames in
        if frames == 8 { FileHandle.standardOutput.write(Data("streaming\n".utf8)) }
    }
    client.created = { id in FileHandle.standardOutput.write(Data("created \(id)\n".utf8)) }
    do {
        let result = arguments[1] == "push"
            ? try await client.push(arguments[7], to: arguments[8])
            : try await client.pull(arguments[7], into: arguments[8])
        FileHandle.standardOutput.write(Data("done \(result.kind) \(result.code ?? "-")\n".utf8))
        exit(0)
    } catch {
        FileHandle.standardOutput.write(Data("done failed \(error)\n".utf8))
        exit(1)
    }
}

/// A child process of this binary that is killed mid-stream.
final class ChildProcess: @unchecked Sendable {
    private let process = Process()
    private let output = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    private var buffer = Data()

    init(_ arguments: [String]) throws {
        process.executableURL = Bundle.main.executableURL
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        let exited = self.exited
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
    }

    /// Waits for a stdout line starting with `prefix`.
    func line(_ prefix: String, seconds: Double = 120) throws -> String {
        let descriptor = output.fileHandleForReading.fileDescriptor
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            for line in String(decoding: buffer, as: UTF8.self).split(separator: "\n")
            where line.hasPrefix(prefix) { return String(line) }
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&request, 1, 200) > 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = read(descriptor, &bytes, bytes.count)
            guard count > 0 else { break }
            buffer.append(contentsOf: bytes[0..<count])
        }
        throw FixtureError.invalid("child did not print \(prefix)")
    }

    func kill() {
        Darwin.kill(process.processIdentifier, SIGKILL)
        exited.wait()
    }
}

// MARK: Guests

extension LeanGuest {
    /// A full guest: the F08 root (which ships `koala-transfer`) with the
    /// F02 writable layer, as in W02C.
    static func bootFull(output: URL, f02: URL, f08: URL) async throws -> LeanGuest {
        let root = output.appendingPathComponent("full", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let initial = root.appendingPathComponent("root.ext4")
        let writable = root.appendingPathComponent("control.ext4")
        for (source, target) in [(f08.appendingPathComponent("root-8192.ext4"), initial),
                                 (f02.appendingPathComponent("writable.ext4"), writable)] {
            guard clonefile(source.path, target.path, 0) == 0, chmod(target.path, 0o600) == 0 else {
                throw FixtureError.invalid("clone \(source.lastPathComponent) errno \(errno)")
            }
        }
        let kernel = f08.appendingPathComponent("vmlinux.container")
        let base = f02.appendingPathComponent("base.ext4")
        let digest = "sha256:" + String(repeating: "f", count: 64)
        let plan = WorkerLaunchPlan(
            profile: .full, runtimeDigest: digest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: base.path, rootFilesystemIdentity: try .capture(path: base.path),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: 2, memoryMiB: 2048, bootTimeoutSeconds: 120)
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
}

// MARK: Cases

func runCopy(output: URL, f02: URL, f08: URL, execStatus: URL, agent: URL,
             hostHelper: URL) async throws -> [CaseResult] {
    var results: [CaseResult] = []
    for profile in [WorkerProfile.lean, .full] {
        results += try await copyProfile(profile, output: output, f02: f02, f08: f08,
                                         execStatus: execStatus, agent: agent, hostHelper: hostHelper)
    }
    return results
}

private func eventually(_ seconds: Double, _ condition: () async throws -> Bool) async rethrows -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return try await condition()
}

private func copyProfile(_ profile: WorkerProfile, output: URL, f02: URL, f08: URL, execStatus: URL,
                         agent: URL, hostHelper: URL) async throws -> [CaseResult] {
    let p = profile.rawValue
    diagnostic("\(p): booting")
    let guest = profile == .lean
        ? try await LeanGuest.boot(output: output, f02: f02, execStatus: execStatus, agent: agent)
        : try await LeanGuest.bootFull(output: output, f02: f02, f08: f08)
    diagnostic("\(p): ready")
    guard let transferBackend = guest.worker.transferBackend else {
        throw FixtureError.invalid("worker has no transfer backend")
    }
    let relay = try Relay(runID: guest.runID, backend: transferBackend)
    defer { relay.stop() }
    let state = output.appendingPathComponent("\(p)/state")
    do { _ = try await Ledger(root: state, runID: guest.runID) }
    let stream = relay.socketRoot.appendingPathComponent("stream.sock")
    var generation = 0
    func startManager() throws -> ManagerProcess {
        generation += 1
        let manager = try ManagerProcess(
            state: state, runID: guest.runID, stream: stream,
            api: relay.socketRoot.appendingPathComponent("api-\(generation).sock"))
        _ = try manager.ready()
        return manager
    }
    var manager = try startManager()
    let area = output.appendingPathComponent("\(p)/host").path
    try FileManager.default.createDirectory(atPath: area + "/outside", withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: URL(fileURLWithPath: area + "/outside/keep"))
    let outsideBefore = walk(area + "/outside")
    let helperState = URL(fileURLWithPath: area + "/helper-state")
    let safe = SafeHostTransfer(helper: hostHelper, stateDirectory: helperState)
    func client() -> CopyClient {
        CopyClient(api: manager.api, vmID: "vm-w04a2b1", runID: guest.runID, safe: safe)
    }
    func clientArguments(_ mode: String, _ a: String, _ b: String) -> [String] {
        ["client", mode, manager.api.path, "vm-w04a2b1", guest.runID, hostHelper.path,
         helperState.path, a, b]
    }
    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String) {
        diagnostic("\(passed ? "PASS" : "FAIL") \(p)-\(name): \(detail)")
        results.append(CaseResult(name: "\(p)-\(name)", passed: passed, detail: detail))
    }
    func hostClean() -> Bool {
        hostStagings(area).isEmpty && walk(area + "/outside") == outsideBefore
    }
    guard try await guest.sh("mkdir -p /work") == 0 else { throw FixtureError.invalid("guest setup") }

    // AC1: host → guest → host with identical content and one manifest.
    let source = area + "/source"
    try makeHostSource(source)
    let sourceBefore = walk(source)
    let up = try await client().push(source, to: "/work/rt")
    let guestModes = try await guest.sh(
        "[ \"$(stat -c %a /work/rt/ro)\" = 555 ] && [ \"$(stat -c %a /work/rt/d/big.bin)\" = 640 ] " +
        "&& [ \"$(stat -c %a /work/rt/d/e/deep)\" = 700 ] && [ \"$(readlink /work/rt/d/link)\" = big.bin ] " +
        "&& [ \"$(wc -c < /work/rt/d/big.bin)\" -eq \((3 << 20) + 12_345) ]")
    let down = try await client().pull("/work/rt", into: area + "/copy")
    let guestClean = try await guest.noStaging("/work")
    record("round-trip",
           up.kind == "completed" && down.kind == "completed" && up.digest != nil
               && up.digest == down.digest && content(area + "/copy") == content(source)
               && walk(source) == sourceBefore && guestModes == 0 && guestClean && hostClean(),
           "up=\(up.kind) down=\(down.kind) digests=\(up.digest == down.digest) " +
           "identical=\(content(area + "/copy") == content(source)) guest-modes=\(guestModes ?? -1)")

    // AC4 explicit replacement, both directions; fail-if-exists keeps the old tree.
    do {
        let existing = area + "/existing"
        try FileManager.default.createDirectory(atPath: existing, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: URL(fileURLWithPath: existing + "/old"))
        let before = walk(existing)
        let refused = try await client().pull("/work/rt", into: existing)
        let kept = walk(existing) == before
        let replaced = try await client().pull("/work/rt", into: existing, replacement: .replace)
        let small = area + "/small"
        try FileManager.default.createDirectory(atPath: small, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: small + "/only"))
        let first = try await client().push(source, to: "/work/rp")
        let guestReplace = try await client().push(small, to: "/work/rp", replacement: "replace")
        let back = try await client().pull("/work/rp", into: area + "/small-back")
        record("replacement",
               refused.local == "TRANSFER_EXISTS" && kept && replaced.kind == "completed"
                   && content(existing) == content(source) && first.kind == "completed"
                   && guestReplace.kind == "completed"
                   && back.kind == "completed" && content(area + "/small-back") == content(small)
                   && hostClean(),
               "refused=\(refused.local ?? "-") kept=\(kept) host-replace=\(replaced.kind) " +
               "guest-replace=\(guestReplace.kind) back=\(back.kind)")
    }

    // AC2: hostile host sources are refused before the guest publishes anything.
    do {
        var outcomes: [String] = []
        for (index, hostile) in ["fifo", "hardlink", "escaping-link"].enumerated() {
            let item = area + "/hostile-\(index)"
            try FileManager.default.createDirectory(atPath: item, withIntermediateDirectories: true)
            try Data("a".utf8).write(to: URL(fileURLWithPath: item + "/a"))
            switch hostile {
            case "fifo": mkfifo(item + "/p", 0o600)
            case "hardlink": link(item + "/a", item + "/b")
            default: try FileManager.default.createSymbolicLink(atPath: item + "/out",
                                                               withDestinationPath: "../outside")
            }
            let before = walk(item)
            let result = try await client().push(item, to: "/work/hostile-\(index)")
            let absent = try await guest.sh("[ ! -e /work/hostile-\(index) ]") == 0
            outcomes.append("\(hostile)=\(result.local ?? "-")/\(result.kind)/\(absent)/\(walk(item) == before)")
        }
        let clean = try await guest.noStaging("/work")
        record("hostile-host-sources",
               outcomes.allSatisfy { $0.hasSuffix("=TRANSFER_INVALID_ENTRY/error/true/true") }
                   && clean && hostClean(),
               outcomes.joined(separator: " "))
    }

    // AC2: hostile guest trees never reach the host.
    do {
        guard try await guest.sh(
            "mkdir -p /work/g-link /work/g-fifo && ln -s /etc /work/g-link/esc " +
            "&& printf x > /work/g-link/f && mkfifo /work/g-fifo/p") == 0 else {
            throw FixtureError.invalid("guest hostile setup")
        }
        var outcomes: [String] = []
        for name in ["g-link", "g-fifo"] {
            let result = try await client().pull("/work/\(name)", into: area + "/\(name)")
            outcomes.append("\(name)=\(result.code ?? "-")/\(walk(area + "/\(name)") == nil)")
        }
        record("hostile-guest-trees",
               outcomes.allSatisfy { $0.hasSuffix("=TRANSFER_INVALID_ENTRY/true") } && hostClean(),
               outcomes.joined(separator: " "))
    }

    // AC2: the host destination's parent is renamed before commit.
    do {
        let parent = area + "/parent", moved = area + "/parent-moved"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let result = try await client().pull("/work/rt", into: parent + "/dest", beforeCommit: {
            guard rename(parent, moved) == 0, mkdir(parent, 0o755) == 0 else {
                throw FixtureError.invalid("rename parent")
            }
        })
        record("host-parent-moved",
               result.local == "TRANSFER_PARENT_MOVED" && walk(parent + "/dest") == nil
                   && walk(moved + "/dest") == nil && hostStagings(parent).isEmpty
                   && hostStagings(moved).isEmpty && hostClean(),
               "local=\(result.local ?? "-") server=\(result.kind)/\(result.code ?? "-")")
    }

    // AC3/AC4: a client killed mid-pull leaves nothing on the host.
    do {
        try FileManager.default.createDirectory(atPath: area + "/killed", withIntermediateDirectories: true)
        let child = try ChildProcess(clientArguments("pull", "/work/rt", area + "/killed/dest"))
        let id = String(try child.line("created ").dropFirst(8))
        _ = try child.line("streaming")
        child.kill()
        let failed = try await eventually(30) {
            (try client().status(id))["errorCode"] as? String == "TRANSFER_CHANNEL_LOST"
        }
        let cleaned = await eventually(10) {
            hostStagings(area + "/killed").isEmpty && walk(area + "/killed/dest") == nil
        }
        record("client-killed-pull", failed && cleaned && hostClean(),
               "failed=\(failed) cleaned=\(cleaned)")
    }

    // AC4: a client killed mid-push; a new client resumes and completes.
    do {
        let child = try ChildProcess(clientArguments("push", source, "/work/resumed"))
        let id = String(try child.line("created ").dropFirst(8))
        _ = try child.line("streaming")
        child.kill()
        let resumed = try await client().push(source, to: "/work/resumed", existing: id)
        let back = try await client().pull("/work/resumed", into: area + "/resumed-back")
        let clean = try await guest.noStaging("/work")
        record("client-killed-push-resumed",
               resumed.kind == "completed" && resumed.digest == up.digest
                   && content(area + "/resumed-back") == content(source) && clean && hostClean(),
               "resumed=\(resumed.kind)/\(resumed.code ?? "-") digest=\(resumed.digest == up.digest)")
    }

    // AC4: the manager is killed with streams in both directions, then restarted.
    do {
        try FileManager.default.createDirectory(atPath: area + "/mk", withIntermediateDirectories: true)
        let pusher = try ChildProcess(clientArguments("push", source, "/work/mk"))
        let puller = try ChildProcess(clientArguments("pull", "/work/rt", area + "/mk/dest"))
        let pushID = String(try pusher.line("created ").dropFirst(8))
        let pullID = String(try puller.line("created ").dropFirst(8))
        _ = try pusher.line("streaming"); _ = try puller.line("streaming")
        manager.kill()
        manager = try startManager()
        let push = try client().status(pushID), pull = try client().status(pullID)
        let guestClean = try await eventually(30) {
            let absent = try await guest.sh("[ ! -e /work/mk ]") == 0
            let clean = try await guest.noStaging("/work")
            return absent && clean
        }
        let hostDone = await eventually(30) {
            hostStagings(area + "/mk").isEmpty && walk(area + "/mk/dest") == nil
        }
        pusher.kill(); puller.kill()
        record("manager-killed",
               push["errorCode"] as? String == "TRANSFER_INTERRUPTED"
                   && pull["errorCode"] as? String == "TRANSFER_INTERRUPTED"
                   && guestClean && hostDone && walk(source) == sourceBefore && hostClean(),
               "push=\(push["errorCode"] ?? "-") pull=\(pull["errorCode"] ?? "-") " +
               "guest-clean=\(guestClean) host-clean=\(hostDone)")
    }

    // AC3/AC4: the worker stops mid-pull; the host is unchanged.
    do {
        try FileManager.default.createDirectory(atPath: area + "/ws", withIntermediateDirectories: true)
        let puller = try ChildProcess(clientArguments("pull", "/work/rt", area + "/ws/dest"))
        let id = String(try puller.line("created ").dropFirst(8))
        _ = try puller.line("streaming")
        let stopped = await guest.worker.stop(force: true, graceSeconds: 5)
        let failed = try await eventually(30) {
            (try client().status(id))["state"] as? String == "failed"
        }
        let code = try client().status(id)["errorCode"] as? String
        let cleaned = await eventually(30) {
            hostStagings(area + "/ws").isEmpty && walk(area + "/ws/dest") == nil
        }
        puller.kill()
        record("worker-stopped",
               stopped.confirmed && failed && cleaned && hostClean() && walk(source) == sourceBefore,
               "confirmed=\(stopped.confirmed) failed=\(failed) code=\(code ?? "-") cleaned=\(cleaned)")
    }
    manager.kill()
    return results
}
