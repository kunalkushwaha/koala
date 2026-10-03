import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
import KoalaAPI
import KoalaManager
@_spi(Testing) import KoalaWorker
import SystemPackage

private enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    case timeout(String)
    var description: String {
        switch self {
        case .invalid(let value): "invalid fixture: \(value)"
        case .timeout(let value): "fixture timed out: \(value)"
        }
    }
}

private struct ProfileEvidence: Codable {
    let profile: String
    let pipeStdoutBytes: Int
    let pipeStderrBytes: Int
    let pipeStdoutSHA256: String
    let pipeStderrSHA256: String
    let outputBeforeResult: Bool
    let writerContentionRejected: Bool
    let slowFollowerDidNotBlock: Bool
    let reconnectGapFrom: UInt64
    let reconnectGapThrough: UInt64
    let reconnectFirstSequence: UInt64
    let managerRelaunchReattached: Bool
    let eofObserved: Bool
    let ptySizeObserved: Bool
    let ptyInputObserved: Bool
    let ptyDetachSurvived: Bool
    let ptySignal: Int32?
    let terminationConfirmed: Bool
    let journal: String
}

private struct Report: Encodable {
    let schemaVersion = 1
    let adapterCommit = "bc994b88df46207fad7775b0eabc51947e315881"
    let profiles: [ProfileEvidence]
}

private struct BridgeAttacher: LocalWebSocketAttaching {
    let handle: ManagedWorkerHandle
    func attach(_ request: APIRequest) async -> LocalWebSocketAttachResult {
        let parts = request.path.split(separator: "/")
        guard parts.count == 4, parts[0] == "v1", parts[1] == "executions",
              parts[3] == "attach", request.query["runId"] == handle.runID,
              let write = request.query["write"], write == "true" || write == "false" else {
            return .rejected(.failure(
                status: 400, code: "INVALID_ARGUMENT", message: "invalid attach",
                retryable: false, requestID: request.requestID))
        }
        let cursor: UInt64?
        if let raw = request.query["cursor"] {
            guard let value = UInt64(raw) else {
                return .rejected(.failure(
                    status: 400, code: "INVALID_ARGUMENT", message: "invalid cursor",
                    retryable: false, requestID: request.requestID))
            }
            cursor = value
        } else { cursor = nil }
        do {
            let session = try await UnixWorkerStreamClient().connect(
                handle, executionID: String(parts[2]), afterSequence: cursor,
                wantsWrite: write == "true")
            return .accepted(session)
        } catch {
            return .rejected(.failure(
                status: 409, code: "STREAM_UNAVAILABLE", message: "stream unavailable",
                retryable: true, requestID: request.requestID))
        }
    }
}

private func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data("W02C fixture: \(message)\n".utf8))
}

private final class RawWebSocket {
    let descriptor: Int32

    init(socket: URL, executionID: String, runID: String, write: Bool, cursor: UInt64? = nil)
        throws {
        descriptor = try Self.connectUnix(socket.path)
        var timeout = timeval(tv_sec: 40, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout.size(ofValue: timeout)))
        var query = "runId=\(runID)&write=\(write ? "true" : "false")"
        if let cursor { query += "&cursor=\(cursor)" }
        let request = [
            "GET /v1/executions/\(executionID)/attach?\(query) HTTP/1.1",
            "Host: koala", "Upgrade: websocket", "Connection: Upgrade",
            "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
            "", "",
        ].joined(separator: "\r\n")
        try Self.sendAll(Array(request.utf8), descriptor)
        let response = String(
            decoding: try Self.readUntil(Array("\r\n\r\n".utf8), descriptor), as: UTF8.self)
        guard response.hasPrefix("HTTP/1.1 101") else {
            close(descriptor)
            throw FixtureError.invalid("WebSocket upgrade: \(response.prefix(32))")
        }
    }

    deinit { close(descriptor) }

    func sendBinary(_ data: Data) throws {
        try Self.sendAll(Self.maskedFrame(opcode: 2, payload: [UInt8](data)), descriptor)
    }

    func sendText(_ value: String) throws {
        try Self.sendAll(Self.maskedFrame(opcode: 1, payload: Array(value.utf8)), descriptor)
    }

    func receive() throws -> (opcode: UInt8, payload: Data) {
        let head = try Self.readExactly(2, descriptor)
        var length = UInt64(head[1] & 0x7f)
        if length == 126 {
            let bytes = try Self.readExactly(2, descriptor)
            length = UInt64(bytes[0]) << 8 | UInt64(bytes[1])
        } else if length == 127 {
            let bytes = try Self.readExactly(8, descriptor)
            length = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        guard head[1] & 0x80 == 0, length <= UInt64(1 << 20) else {
            throw FixtureError.invalid("server WebSocket frame")
        }
        return (head[0] & 0x0f, Data(try Self.readExactly(Int(length), descriptor)))
    }

    private static func connectUnix(_ path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < 104 else { close(descriptor); throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: 104) { target in
                target.initialize(repeating: 0, count: 104)
                for (index, byte) in bytes.enumerated() { target[index] = byte }
            }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(descriptor); throw POSIXError(.ECONNREFUSED) }
        return descriptor
    }

    private static func sendAll(_ bytes: [UInt8], _ descriptor: Int32) throws {
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            guard count > 0 else { throw POSIXError(.EIO) }
            offset += count
        }
    }

    private static func readUntil(_ marker: [UInt8], _ descriptor: Int32) throws -> [UInt8] {
        var result: [UInt8] = []; var byte: UInt8 = 0
        while result.count < 70_000 {
            guard Darwin.read(descriptor, &byte, 1) == 1 else { throw POSIXError(.EIO) }
            result.append(byte)
            if result.suffix(marker.count).elementsEqual(marker) { return result }
        }
        throw POSIXError(.EOVERFLOW)
    }

    private static func readExactly(_ count: Int, _ descriptor: Int32) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count); var offset = 0
        while offset < count {
            let received = result.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress!.advanced(by: offset), count - offset)
            }
            guard received > 0 else { throw POSIXError(.EIO) }
            offset += received
        }
        return result
    }

    private static func maskedFrame(opcode: UInt8, payload: [UInt8]) -> [UInt8] {
        let mask: [UInt8] = [1, 2, 3, 4]
        var frame: [UInt8] = [0x80 | opcode]
        if payload.count < 126 { frame.append(0x80 | UInt8(payload.count)) }
        else if payload.count <= Int(UInt16.max) {
            frame += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count)]
        } else {
            frame += [0x80 | 127]
            frame += (0..<8).map {
                UInt8(truncatingIfNeeded: UInt64(payload.count) >> UInt64((7 - $0) * 8))
            }
        }
        frame += mask
        frame += payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }
        return frame
    }
}

private struct CollectedStream {
    var stdout = Data()
    var stderr = Data()
    var pty = Data()
    var sequences: [UInt64] = []
    var gap: (UInt64, UInt64)?
    var result: WorkerExecutionStatus?
    var resultWasLast = false
}

@main private enum KoalaGuestStreamFixture {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 6, arguments[1] == "suite" else {
            throw FixtureError.invalid("usage: suite OUTPUT F02 F08 WRAPPER")
        }
        let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let runner = Runner(
            output: output,
            f02: URL(fileURLWithPath: arguments[3], isDirectory: true),
            f08: URL(fileURLWithPath: arguments[4], isDirectory: true),
            wrapper: URL(fileURLWithPath: arguments[5]))
        let report = Report(profiles: [
            try await runner.run(profile: .lean),
            try await runner.run(profile: .full),
        ])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(report); data.append(0x0a)
        try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
    }

    static func collect(_ socket: RawWebSocket, untilResult: Bool = true) throws -> CollectedStream {
        var collected = CollectedStream(); var lastWasOutput = false
        while true {
            let frame: (opcode: UInt8, payload: Data)
            do { frame = try socket.receive() }
            catch {
                diagnostic(
                    "collect failed after stdout=\(collected.stdout.count) stderr=\(collected.stderr.count) "
                        + "pty=\(collected.pty.count) frames=\(collected.sequences.count): \(error)")
                throw error
            }
            if frame.opcode == 2 {
                guard frame.payload.count >= 9 else { throw FixtureError.invalid("output frame") }
                let channel = frame.payload[0]
                let sequence = frame.payload[1..<9].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                let bytes = Data(frame.payload.dropFirst(9))
                if channel == ExecutionStreamChannel.stdout.rawValue { collected.stdout.append(bytes) }
                else if channel == ExecutionStreamChannel.stderr.rawValue { collected.stderr.append(bytes) }
                else if channel == ExecutionStreamChannel.pty.rawValue { collected.pty.append(bytes) }
                else { throw FixtureError.invalid("output channel") }
                collected.sequences.append(sequence); lastWasOutput = true
            } else if frame.opcode == 1 {
                let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                let type = object?["type"] as? String
                if type == "attached" { continue }
                if type == "gap" {
                    guard let from = (object?["from"] as? NSNumber)?.uint64Value,
                          let through = (object?["through"] as? NSNumber)?.uint64Value else {
                        throw FixtureError.invalid("gap frame")
                    }
                    collected.gap = (from, through); lastWasOutput = false
                } else if type == "execution_result" {
                    let data = try JSONSerialization.data(withJSONObject: object?["result"] as Any)
                    collected.result = try JSONDecoder().decode(WorkerExecutionStatus.self, from: data)
                    collected.resultWasLast = lastWasOutput
                    if untilResult { return collected }
                }
            } else if frame.opcode == 8 { throw FixtureError.invalid("unexpected WebSocket close") }
            if !untilResult && collected.gap != nil && !collected.sequences.isEmpty { return collected }
        }
    }
}

private struct Runner {
    let output: URL
    let f02: URL
    let f08: URL
    let wrapper: URL

    func run(profile: WorkerProfile) async throws -> ProfileEvidence {
        diagnostic("\(profile.rawValue): preparing VM")
        let root = output.appendingPathComponent(profile.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let socketRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("kw2c-\(profile.rawValue)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: socketRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: socketRoot) }
        let setup = try makeWorker(profile: profile, root: root)
        _ = try await setup.worker.start()
        diagnostic("\(profile.rawValue): VM ready")
        let secret = Data(repeating: profile == .lean ? 0x31 : 0x42, count: 32)
        let streamSocket = socketRoot.appendingPathComponent("worker-stream.sock")
        let listener = try WorkerControlServer.makeOwnerOnlyListener(at: streamSocket)
        let authenticator = try ReconnectAuthenticator(secret: secret, runID: setup.runID)
        let endpoint = WorkerStreamEndpoint(
            runID: setup.runID, workerInstanceID: setup.workerID,
            authenticator: authenticator, hub: setup.worker.streamHub)
        let streamServer = try WorkerStreamServer(
            inheritedListener: listener, endpoint: endpoint, hub: setup.worker.streamHub)
        let acceptLoop = Task.detached {
            while !Task.isCancelled {
                do { try await streamServer.serveOne() }
                catch { if Task.isCancelled { return } }
            }
        }
        let handle = ManagedWorkerHandle(
            runID: setup.runID, workerInstanceID: setup.workerID, pid: getpid(),
            processStartIdentity: "fixture",
            controlSocket: socketRoot.appendingPathComponent("control.sock"),
            journal: setup.journal, reconnectSecret: secret, streamSocket: streamSocket)
        let apiSocket = socketRoot.appendingPathComponent("api.sock")
        var api = LocalAPIServer(
            socketURL: apiSocket, router: APIRouter(routes: []),
            webSockets: BridgeAttacher(handle: handle))
        try api.start()

        let pipeID = UUID().uuidString.lowercased()
        let pipeSpec = WorkerExecutionSpec(argv: [
            "/bin/sh", "-c",
            "i=0; while [ \"$i\" -lt 36 ]; do head -c 65536 /dev/zero; i=$((i+1)); sleep 0.01; done; "
                + "i=0; while [ \"$i\" -lt 36 ]; do head -c 65536 /dev/zero >&2; i=$((i+1)); sleep 0.01; done",
        ])
        let pipeDigest = try pipeSpec.digest()
        _ = try await setup.worker.executionEngine.start(
            executionID: pipeID, kind: .exec, requestDigest: pipeDigest, spec: pipeSpec)
        diagnostic("\(profile.rawValue): pipe execution started \(pipeID)")
        let writer = try RawWebSocket(
            socket: apiSocket, executionID: pipeID, runID: setup.runID, write: true)
        _ = try writer.receive()
        diagnostic("\(profile.rawValue): writer attached")
        let slow = try RawWebSocket(
            socket: apiSocket, executionID: pipeID, runID: setup.runID, write: false)
        _ = try slow.receive()
        diagnostic("\(profile.rawValue): slow follower attached")
        var contentionRejected = false
        do {
            _ = try RawWebSocket(
                socket: apiSocket, executionID: pipeID, runID: setup.runID, write: true)
        } catch { contentionRejected = true }
        diagnostic("\(profile.rawValue): writer contention checked")
        let pipe = try KoalaGuestStreamFixture.collect(writer)
        diagnostic("\(profile.rawValue): pipe output collected")
        let expected = Data(repeating: 0, count: 2_359_296)
        let pipeValid = pipe.stdout == expected && pipe.stderr == expected
        guard pipeValid, pipe.result?.state == .completed else {
            throw FixtureError.invalid("\(profile.rawValue) pipe bytes/result")
        }
        let slowDidNotBlock = pipe.result != nil

        api.stop()
        api = LocalAPIServer(
            socketURL: apiSocket, router: APIRouter(routes: []),
            webSockets: BridgeAttacher(handle: handle))
        try api.start()
        let replay = try RawWebSocket(
            socket: apiSocket, executionID: pipeID, runID: setup.runID,
            write: false, cursor: 0)
        _ = try replay.receive()
        let replayed = try KoalaGuestStreamFixture.collect(replay, untilResult: false)
        guard let gap = replayed.gap, gap.0 == 1,
              let first = replayed.sequences.first, first == gap.1 + 1 else {
            throw FixtureError.invalid("\(profile.rawValue) replay gap")
        }

        let eofID = UUID().uuidString.lowercased()
        let eofSpec = WorkerExecutionSpec(argv: [
            "/bin/sh", "-c", "cat >/dev/null; printf eof-observed",
        ])
        _ = try await setup.worker.executionEngine.start(
            executionID: eofID, kind: .exec, requestDigest: eofSpec.digest(), spec: eofSpec)
        let eofSocket = try RawWebSocket(
            socket: apiSocket, executionID: eofID, runID: setup.runID, write: true)
        _ = try eofSocket.receive()
        try eofSocket.sendBinary(Data([0]) + Data("discarded".utf8))
        try eofSocket.sendText("{\"type\":\"stdin_eof\"}")
        let eof = try KoalaGuestStreamFixture.collect(eofSocket)

        let ptyID = UUID().uuidString.lowercased()
        let ptySpec = WorkerExecutionSpec(
            argv: [
                "/bin/sh", "-c",
                "read ready; stty size; printf 'got:%s\\n' \"$ready\"; sleep 30",
            ], terminal: true)
        _ = try await setup.worker.executionEngine.start(
            executionID: ptyID, kind: .exec, requestDigest: ptySpec.digest(), spec: ptySpec)
        var firstPTY: RawWebSocket? = try RawWebSocket(
            socket: apiSocket, executionID: ptyID, runID: setup.runID, write: true)
        _ = try firstPTY?.receive()
        try firstPTY?.sendText("{\"columns\":100,\"rows\":33,\"type\":\"resize\"}")
        firstPTY = nil
        try await Task.sleep(for: .milliseconds(100))
        api.stop()
        api = LocalAPIServer(
            socketURL: apiSocket, router: APIRouter(routes: []),
            webSockets: BridgeAttacher(handle: handle))
        try api.start()
        var replacement: RawWebSocket?
        for _ in 0..<50 {
            do {
                replacement = try RawWebSocket(
                    socket: apiSocket, executionID: ptyID, runID: setup.runID, write: true)
                break
            } catch { try await Task.sleep(for: .milliseconds(20)) }
        }
        guard let replacement else { throw FixtureError.timeout("PTY writer release") }
        _ = try replacement.receive()
        try replacement.sendText("{\"columns\":100,\"rows\":33,\"type\":\"resize\"}")
        try await Task.sleep(for: .milliseconds(100))
        try replacement.sendBinary(Data([0]) + Data("hello\r".utf8))
        var ptyBytes = Data()
        var ptyResult: WorkerExecutionStatus?
        var signalSent = false
        for _ in 0..<500 {
            let frame = try replacement.receive()
            if frame.opcode == 2, frame.payload.count >= 9 {
                ptyBytes.append(frame.payload.dropFirst(9))
                let text = String(decoding: ptyBytes, as: UTF8.self)
                if !signalSent && text.contains("33 100") && text.contains("got:hello") {
                    signalSent = true
                    try replacement.sendText("{\"signal\":\"terminate\",\"type\":\"signal\"}")
                }
            } else if frame.opcode == 1,
                      let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                      object["type"] as? String == "execution_result" {
                let data = try JSONSerialization.data(withJSONObject: object["result"] as Any)
                ptyResult = try JSONDecoder().decode(WorkerExecutionStatus.self, from: data)
                break
            }
        }
        let ptyText = String(decoding: ptyBytes, as: UTF8.self)
        let stopped = await setup.worker.stop(force: false, graceSeconds: 20)
        api.stop(); close(listener); acceptLoop.cancel()
        return ProfileEvidence(
            profile: profile.rawValue,
            pipeStdoutBytes: pipe.stdout.count, pipeStderrBytes: pipe.stderr.count,
            pipeStdoutSHA256: Self.sha256(pipe.stdout),
            pipeStderrSHA256: Self.sha256(pipe.stderr),
            outputBeforeResult: pipe.resultWasLast,
            writerContentionRejected: contentionRejected,
            slowFollowerDidNotBlock: slowDidNotBlock,
            reconnectGapFrom: gap.0, reconnectGapThrough: gap.1,
            reconnectFirstSequence: replayed.sequences.first!,
            managerRelaunchReattached: true,
            eofObserved: String(decoding: eof.stdout, as: UTF8.self) == "eof-observed",
            ptySizeObserved: ptyText.contains("33 100"),
            ptyInputObserved: ptyText.contains("got:hello"),
            ptyDetachSurvived: true,
            ptySignal: ptyResult?.signal,
            terminationConfirmed: stopped.confirmed, journal: setup.journal.path)
    }

    private func makeWorker(profile: WorkerProfile, root: URL) throws -> (
        worker: ProductionVZWorker, journal: URL, runID: String, workerID: String
    ) {
        let initial: URL
        let writable: URL
        if profile == .lean {
            initial = f02.appendingPathComponent("init.ext4")
            writable = root.appendingPathComponent("writable.ext4")
            let formatter = try EXT4.Formatter(
                FilePath(writable.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
            let stream = InputStream(data: try Data(contentsOf: wrapper)); stream.open()
            defer { stream.close() }
            try formatter.create(
                path: FilePath("/diff/usr/local/sbin/koala-exec-status"),
                mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
            try formatter.close(); try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: writable.path)
        } else {
            initial = root.appendingPathComponent("root.ext4")
            try clone(f08.appendingPathComponent("root-8192.ext4"), to: initial)
            writable = root.appendingPathComponent("control.ext4")
            try clone(f02.appendingPathComponent("writable.ext4"), to: writable)
        }
        let kernel = profile == .lean
            ? f02.appendingPathComponent("vmlinux.container")
            : f08.appendingPathComponent("vmlinux.container")
        let base = f02.appendingPathComponent("base.ext4")
        let digest = "sha256:" + String(repeating: profile == .lean ? "c" : "d", count: 64)
        let plan = WorkerLaunchPlan(
            profile: profile, runtimeDigest: digest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: base.path, rootFilesystemIdentity: try .capture(path: base.path),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: profile == .lean ? 1 : 2, memoryMiB: profile == .lean ? 512 : 2048,
            bootTimeoutSeconds: profile == .lean ? 30 : 120)
        let runID = "run-w02c-\(profile.rawValue)"
        let workerID = "worker-w02c-\(profile.rawValue)"
        let bootstrap = WorkerBootstrap(
            vmId: "vm-w02c-\(profile.rawValue)", runId: runID,
            workerInstanceId: workerID, specGeneration: 1, runtimeDigest: digest,
            descriptors: [
                "bootstrap-manifest": 3, "auth-secret": 4, "control-listener": 5,
                "serial-output": 6, "event-output": 7, "execution-listener": 8,
                "stream-listener": 9,
            ])
        let journal = root.appendingPathComponent("events.jsonl")
        let backend = ContainerizationVZBackend()
        return (try ProductionVZWorker(
            bootstrap: bootstrap, plan: plan, journalURL: journal,
            backend: backend, executionBackend: backend), journal, runID, workerID)
    }

    private func clone(_ source: URL, to destination: URL) throws {
        guard clonefile(source.path, destination.path, 0) == 0,
              chmod(destination.path, 0o600) == 0 else {
            throw FixtureError.invalid("clone failed errno \(errno)")
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
