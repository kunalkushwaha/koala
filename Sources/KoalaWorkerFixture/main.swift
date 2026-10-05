import Darwin
import Foundation
import KoalaWorker

private struct RunResult: Codable {
    let profile: WorkerProfile
    let runtimeDigest: String
    let iteration: Int
    let ready: Bool
    let serialBytes: Int
    let serialDiscardedBytes: Int
    let journalHighWater: UInt64
    let termination: WorkerTerminationEvidence
    let reconnectAuthenticated: Bool
    let replayRejected: Bool
    let journalRecovered: Bool
}

private struct Report: Codable {
    let schemaVersion: Int
    let runs: [RunResult]
    let invalidRuntimeRejected: Bool
    let reconnectAuthenticated: Bool
    let replayRejected: Bool
    let journalRecovered: Bool
    let serialFloodBounded: Bool
}

@main struct Main {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.first == "control-client" {
                guard args.count == 5 else { usage() }
                try controlClient(
                    socket: URL(fileURLWithPath: args[1]), secretHex: args[2],
                    runID: args[3], nonce: args[4])
                return
            }
            guard args.count == 4, args[0] == "suite" else { usage() }
            let report = try await suite(
                f02: URL(fileURLWithPath: args[1]), f08: URL(fileURLWithPath: args[2]),
                work: URL(fileURLWithPath: args[3]))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report) + Data([0x0a]))
        } catch {
            FileHandle.standardError.write(Data("koala-worker-fixture: \(error)\n".utf8)); exit(1)
        }
    }

    private static func suite(f02: URL, f08: URL, work: URL) async throws -> Report {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var runs: [RunResult] = []
        for profile in [WorkerProfile.lean, .full] {
            for iteration in 1...2 {
                runs.append(try await run(
                    profile: profile, iteration: iteration, f02: f02, f08: f08, work: work))
            }
        }
        let runtime = runtimeDigest(for: .lean)
        var invalidRuntimeRejected = false
        do {
            _ = try ProductionVZWorker(
                bootstrap: bootstrap(profile: .lean, runtime: "sha256:" + String(repeating: "b", count: 64)),
                plan: try plan(profile: .lean, runtime: runtime, f02: f02, f08: f08,
                           writable: f02.appendingPathComponent("writable.ext4")),
                journalURL: work.appendingPathComponent("invalid.jsonl"))
        } catch WorkerError.incompatible { invalidRuntimeRejected = true }

        guard let reconnectRun = runs.first(where: { $0.profile == .lean && $0.iteration == 1 })
        else { throw WorkerError.backend("missing reconnect run") }

        let ring = BoundedSerialRing(capacity: 64 << 10)
        ring.append(Data(repeating: 0x78, count: 2 << 20))
        let serialFloodBounded = ring.snapshot.data.count == 64 << 10
            && ring.snapshot.discardedBytes == (2 << 20) - (64 << 10)
        return Report(
            schemaVersion: 1, runs: runs,
            invalidRuntimeRejected: invalidRuntimeRejected,
            reconnectAuthenticated: reconnectRun.reconnectAuthenticated,
            replayRejected: reconnectRun.replayRejected,
            journalRecovered: reconnectRun.journalRecovered,
            serialFloodBounded: serialFloodBounded)
    }

    private static func run(
        profile: WorkerProfile, iteration: Int, f02: URL, f08: URL, work: URL
    ) async throws -> RunResult {
        let directory = work.appendingPathComponent("\(profile.rawValue)-\(iteration)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let source = profile == .lean
            ? f02.appendingPathComponent("writable.ext4")
            : f08.appendingPathComponent("root-8192.ext4")
        let writable = directory.appendingPathComponent(
            profile == .lean ? "writable.ext4" : "full-root.ext4")
        guard copyfile(source.path, writable.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw WorkerError.backend("clone fixture: \(errno)")
        }
        let controlWritable: URL
        if profile == .full {
            controlWritable = directory.appendingPathComponent("control-writable.ext4")
            guard copyfile(
                f02.appendingPathComponent("writable.ext4").path, controlWritable.path,
                nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
                throw WorkerError.backend("clone control writable: \(errno)")
            }
        } else { controlWritable = writable }
        let runtime = runtimeDigest(for: profile)
        let identity = bootstrap(profile: profile, runtime: runtime)
        let journalURL = directory.appendingPathComponent("events.jsonl")
        let worker = try ProductionVZWorker(
            bootstrap: identity,
            plan: try plan(
                profile: profile, runtime: runtime, f02: f02, f08: f08,
                writable: profile == .lean ? writable : controlWritable,
                fullRoot: profile == .full ? writable : nil),
            journalURL: journalURL)
        let ready = try await worker.start()
        let reconnect: (Bool, Bool, Bool)
        if profile == .lean && iteration == 1 {
            reconnect = try await exerciseReconnect(
                worker: worker, identity: identity, journalURL: journalURL)
        } else { reconnect = (true, true, true) }
        let termination = await worker.stop(force: iteration == 2)
        return RunResult(
            profile: profile, runtimeDigest: runtime,
            iteration: iteration, ready: ready.phase == .ready,
            serialBytes: ready.serialTail.count,
            serialDiscardedBytes: ready.serialDiscardedBytes,
            journalHighWater: ready.lastJournalSequence, termination: termination,
            reconnectAuthenticated: reconnect.0, replayRejected: reconnect.1,
            journalRecovered: reconnect.2)
    }

    private static func exerciseReconnect(
        worker: ProductionVZWorker, identity: WorkerBootstrap, journalURL: URL
    ) async throws -> (Bool, Bool, Bool) {
        let secret = Data(repeating: 9, count: 32)
        let clientAuth = try ReconnectAuthenticator(secret: secret, runID: identity.runId)
        let serverAuth = try ReconnectAuthenticator(secret: secret, runID: identity.runId)
        let endpoint = WorkerControlEndpoint(worker: worker, authenticator: serverAuth)
        let socketDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kc07-\(UUID().uuidString.prefix(12))")
        let socket = socketDirectory.appendingPathComponent("control.sock")
        let listener = try WorkerControlServer.makeOwnerOnlyListener(at: socket)
        defer {
            close(listener); unlink(socket.path)
            try? FileManager.default.removeItem(at: socketDirectory)
        }
        let server = try WorkerControlServer(inheritedListener: listener, endpoint: endpoint)
        let serving = Task { try await server.serveOne() }
        let nonce = ReconnectAuthenticator.makeNonce()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.arguments = [
            "control-client", socket.path,
            secret.map { String(format: "%02x", $0) }.joined(), identity.runId, nonce,
        ]
        let output = Pipe(); process.standardOutput = output; process.standardError = Pipe()
        try process.run(); process.waitUntilExit()
        try await serving.value
        let authenticated = process.terminationStatus == 0
            && output.fileHandleForReading.readDataToEndOfFile() == Data("authenticated\n".utf8)
        let replay = WorkerControlRequest(
            operation: "status", runId: identity.runId, nonce: nonce,
            proof: clientAuth.proof(operation: "status", nonce: nonce))
        var replayRejected = false
        do { _ = try await endpoint.handle(JSONEncoder().encode(replay)) }
        catch WorkerError.replayedNonce { replayRejected = true }
        let observed = await worker.observation()
        let reopened = try WorkerJournal(
            url: journalURL, runID: identity.runId, workerID: identity.workerInstanceId)
        return (authenticated, replayRejected, reopened.highWater == observed.lastJournalSequence)
    }

    private static func controlClient(
        socket: URL, secretHex: String, runID: String, nonce: String
    ) throws {
        guard let secret = decodeHex(secretHex) else { throw WorkerError.authenticationFailed }
        let auth = try ReconnectAuthenticator(secret: secret, runID: runID)
        let request = WorkerControlRequest(
            operation: "status", runId: runID, nonce: nonce,
            proof: auth.proof(operation: "status", nonce: nonce))
        let descriptor = try WorkerControlServer.connect(to: socket)
        defer { close(descriptor) }
        let responseData = try WorkerControlServer.exchange(JSONEncoder().encode(request), on: descriptor)
        let response = try JSONDecoder().decode(WorkerControlResponse.self, from: responseData)
        guard response.runId == runID, response.nonce == nonce, response.phase == .ready,
              auth.verifyResponse(response, nonce: nonce) else {
            throw WorkerError.authenticationFailed
        }
        FileHandle.standardOutput.write(Data("authenticated\n".utf8))
    }

    private static func decodeHex(_ value: String) -> Data? {
        guard value.count.isMultiple(of: 2) else { return nil }
        var result = Data(); var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            result.append(byte); index = next
        }
        return result
    }

    private static func bootstrap(profile: WorkerProfile, runtime: String) -> WorkerBootstrap {
        WorkerBootstrap(
            vmId: "vm-\(profile.rawValue)", runId: "run-\(profile.rawValue)-\(UUID().uuidString)",
            workerInstanceId: "worker-\(UUID().uuidString)", specGeneration: 1,
            runtimeDigest: runtime, descriptors: [
                "bootstrap-manifest": 3, "auth-secret": 4, "serial-output": 5,
                "event-output": 6, "control-listener": 7,
                "execution-listener": 9, "stream-listener": 10,
            ])
    }

    private static func runtimeDigest(for profile: WorkerProfile) -> String {
        switch profile {
        case .lean: "sha256:de049750721df93730726871ee20b5d0bedb098926be72a86bef0dbe9e33da48"
        case .full: "sha256:1d1e4d5e9ac664a4fef171159c95e8a4f6a6b2b1d379ad45c4d163a7268b15e7"
        }
    }

    private static func plan(
        profile: WorkerProfile, runtime: String, f02: URL, f08: URL, writable: URL,
        fullRoot: URL? = nil
    ) throws -> WorkerLaunchPlan {
        let kernel = (profile == .lean ? f02 : f08)
            .appendingPathComponent("vmlinux.container").path
        let initial = profile == .lean
            ? f02.appendingPathComponent("init.ext4").path : fullRoot!.path
        let root = f02.appendingPathComponent("base.ext4").path
        return WorkerLaunchPlan(
            profile: profile, runtimeDigest: runtime,
            kernelPath: kernel, kernelIdentity: try .capture(path: kernel),
            initialFilesystemPath: initial,
            initialFilesystemIdentity: try .capture(path: initial),
            rootFilesystemPath: root,
            rootFilesystemIdentity: try .capture(path: root),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: profile == .lean ? 1 : 2,
            memoryMiB: profile == .lean ? 384 : 1024,
            bootTimeoutSeconds: profile == .lean ? 30 : 90)
    }

    private static func usage() -> Never {
        FileHandle.standardError.write(Data("usage: koala-worker-fixture suite F02 F08 WORK\n".utf8))
        exit(64)
    }
}
