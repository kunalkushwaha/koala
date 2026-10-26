import KoalaSystem
import Foundation
import KoalaCore

public enum SafeHostTransferError: Error, Equatable, Sendable {
    case invalidPath(String)
    /// The helper refused the transfer with a stable `TRANSFER_*` code.
    case refused(String)
    case helperFailed(String)
}

/// Host-side transfer endpoints for a CLI. Materialization and source walks
/// run in the audited `koala-transfer` helper (descriptor-relative, no-follow,
/// staged and atomically published); this type only selects paths and
/// translates frames.
public struct SafeHostTransfer: Sendable {
    public let helper: URL
    public let stateDirectory: URL

    public init(helper: URL, stateDirectory: URL) {
        self.helper = helper; self.stateDirectory = stateDirectory
    }

    /// Resolves the destination's parent once (user-chosen links such as
    /// `/tmp` are honoured, as `cp` does); the final name is never followed.
    public static func canonicalDestination(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard path.hasPrefix("/"), !name.isEmpty, name != "/", name != ".", name != "..",
              (try? TransferPath.components(name)) != nil else {
            throw SafeHostTransferError.invalidPath(path)
        }
        return try realPath(url.deletingLastPathComponent().path) + "/" + name
    }

    /// Resolves the selected source root once; nothing inside it is followed.
    public static func canonicalSource(_ path: String) throws -> String {
        guard path.hasPrefix("/") else { throw SafeHostTransferError.invalidPath(path) }
        return try realPath(path)
    }

    private static func realPath(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else { throw SafeHostTransferError.invalidPath(path) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func limitArguments(_ limits: FileTransferLimits) -> [String] {
        [limits.maxEntries, limits.maxTotalBytes, limits.maxEntryBytes].map(String.init)
    }

    /// Starts materializing a from-guest stream at `destination`.
    public func receive(
        into destination: String, replacement: FileTransferReplacement,
        limits: FileTransferLimits, transferID: String
    ) throws -> HostTransferSink {
        let state = try preparedStateDirectory()
        let canonical = try Self.canonicalDestination(destination)
        return try HostTransferSink(
            helper: helper, destination: canonical, transferID: transferID, state: state,
            arguments: ["receive", canonical, replacement.rawValue, transferID]
                + Self.limitArguments(limits) + [state])
    }

    /// Removes the private staging tree of a receive whose helper (or whose
    /// CLI) died before publishing. Only `.koala-transfer-<transferID>` beside
    /// `destination` is touched, descriptor-relatively and without following
    /// links; an absent staging tree is success.
    public func abort(destination: String, transferID: String) throws {
        try Self.abort(helper: helper, destination: try Self.canonicalDestination(destination),
                       transferID: transferID)
    }

    static func abort(helper: URL, destination: String, transferID: String) throws {
        try run(helper: helper, ["abort", destination, transferID])
    }

    /// S04A2B2: after a receiving helper died, settles what it left. The
    /// helper's `recover` records the commit iff its prepared tree is at the
    /// destination, then removes the staging tree and the intent record; a
    /// published destination is never removed.
    static func recover(helper: URL, destination: String, transferID: String, state: String) throws {
        try run(helper: helper, ["recover", destination, transferID, state])
    }

    private static func run(helper: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        exited.wait()
        guard process.terminationStatus == 0 else {
            throw SafeHostTransferError.helperFailed("\(arguments[0]) exited \(process.terminationStatus)")
        }
    }

    /// S04A2B2: the manifest digest a receive recorded as committed for
    /// TRANSFER_ID (`v1 committed sha256:HEX`), or nil.
    static func committedDigest(state: String, transferID: String) -> String? {
        guard validID(transferID),
              let data = FileManager.default.contents(atPath: state + "/\(transferID).committed"),
              data.count <= 128, let text = String(data: data, encoding: .utf8) else { return nil }
        let prefix = "v1 committed sha256:"
        guard text.hasPrefix(prefix), text.hasSuffix("\n") else { return nil }
        let hex = text.dropFirst(prefix.count).dropLast()
        guard hex.count == 64, hex.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return nil
        }
        return "sha256:" + hex
    }

    /// S04A2B2: removes TRANSFER_ID's commit record (and write temporaries)
    /// once its CLI has decided the transfer; IDs are never reused and a
    /// pull never resumes. A `.prepared` record is left for `recover`.
    public func forget(transferID: String) {
        guard Self.validID(transferID) else { return }
        for name in ["\(transferID).committed", "\(transferID).committed.tmp", "\(transferID).prepared.tmp"] {
            _ = unlink(stateDirectory.appendingPathComponent(name).path)
        }
    }

    /// S04A2B2: removes `<UUID>.committed` records older than AGE, which
    /// earlier CLIs left (each is a finished pull's). Returns how many.
    @discardableResult
    public func sweepCommitted(olderThan age: TimeInterval = 86_400, now: Date = Date()) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: stateDirectory.path) else { return 0 }
        var removed = 0
        for name in names where name.hasSuffix(".committed") && Self.validID(String(name.dropLast(10))) {
            let path = stateDirectory.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  now.timeIntervalSince1970 - Double(modificationSeconds(info)) > age,
                  unlink(path) == 0 else { continue }
            removed += 1
        }
        return removed
    }

    static func validID(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    private func preparedStateDirectory() throws -> String {
        try FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return try Self.realPath(stateDirectory.path)
    }

    /// Walks `source` and yields its frames, ending with the manifest.
    public func send(
        from source: String, limits: FileTransferLimits, transferID: String
    ) throws -> AsyncThrowingStream<TransferFrame, Error> {
        let helper = try HelperProcess(helper: helper, arguments: [
            "send", try Self.canonicalSource(source), transferID,
        ] + Self.limitArguments(limits))
        return AsyncThrowingStream { continuation in
            let reader = Thread {
                do {
                    var manifest = false
                    while let body = try helper.readFrame() {
                        let frame = try TransferAgentCodec.decode(body)
                        if case .error(let code) = frame {
                            throw SafeHostTransferError.refused(code)
                        }
                        continuation.yield(frame)
                        if case .manifest = frame { manifest = true; break }
                    }
                    // S04A2B2: output that ends before the manifest is the
                    // helper dying, never the end of the tree.
                    guard manifest else { throw SafeHostTransferError.helperFailed("no manifest") }
                    continuation.finish()
                } catch SafeHostTransferError.helperFailed {
                    helper.terminate()
                    continuation.finish(throwing: SafeHostTransferError.helperFailed(helper.ending))
                } catch {
                    continuation.finish(throwing: error)
                }
                helper.terminate()
            }
            continuation.onTermination = { _ in helper.terminate() }
            reader.start()
        }
    }
}

/// A from-guest materialization in progress. Whenever the helper ends
/// without publishing (refusal, crash, broken pipe or cancel), only the
/// private staging tree is removed and an existing destination is untouched.
public final class HostTransferSink: @unchecked Sendable {
    private let helper: HelperProcess
    private let helperURL: URL
    private let destination: String
    private let transferID: String
    private let state: String
    private let lock = NSLock()
    private var recovered = false

    fileprivate init(helper: URL, destination: String, transferID: String, state: String,
                     arguments: [String]) throws {
        self.helper = try HelperProcess(helper: helper, arguments: arguments)
        helperURL = helper; self.destination = destination; self.transferID = transferID
        self.state = state
    }

    var helperPID: Int32 { helper.pid }

    /// S04A2B2: the helper died after publishing, and `recover` confirmed it.
    public var completedByRecovery: Bool { lock.withLock { recovered } }

    /// Delivers one frame and returns the helper's reply: an acknowledgement,
    /// or the manifest acknowledgement once the tree is published.
    public func accept(_ frame: TransferFrame) async throws -> TransferFrame {
        let body = try TransferAgentCodec.encode(frame)
        let helper = self.helper
        let reply: TransferFrame
        do {
            reply = try await Self.blocking {
                try helper.writeFrame(body)
                guard let data = try helper.readFrame() else {
                    throw SafeHostTransferError.helperFailed("helper ended")
                }
                return try TransferAgentCodec.decode(data)
            }
        } catch {
            // S04A2B2: the helper died or its pipe broke. Its intent record
            // decides whether the tree was published before it did; if so,
            // the commit is acknowledged as the helper would have.
            if let digest = await settle() {
                lock.withLock { recovered = true }
                return .manifestAck(digest: digest)
            }
            throw SafeHostTransferError.helperFailed(helper.ending)
        }
        if case .error(let code) = reply {
            await finish(published: false)
            throw SafeHostTransferError.refused(code)
        }
        if case .manifestAck = reply { await finish(published: true) }
        return reply
    }

    /// Stops the transfer; only the staging tree is removed.
    public func cancel() async {
        let helper = self.helper
        _ = try? await Self.blocking { () -> Bool in
            try? helper.writeFrame(Data([5]))
            _ = try? helper.readFrame()
            return true
        }
        await finish(published: false)
    }

    private func finish(published: Bool) async {
        if !published { _ = await settle() }
        else { let helper = self.helper; _ = try? await Self.blocking { helper.terminate(); return true } }
    }

    /// Reaps the helper, then lets `recover` settle what it left (a helper
    /// that exited on its own already cleaned up; this covers one killed or
    /// wedged before it could). The digest if the commit is recorded.
    private func settle() async -> String? {
        let (helper, url, destination, id, state) = (self.helper, helperURL, self.destination, transferID, self.state)
        let digest = try? await Self.blocking { () -> String? in
            helper.terminate()
            try? SafeHostTransfer.recover(helper: url, destination: destination, transferID: id, state: state)
            return SafeHostTransfer.committedDigest(state: state, transferID: id)
        }
        return digest ?? nil
    }

    private static func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// The helper process with length-prefixed framing on its stdio.
final class HelperProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var finished = false
    /// Signalled on exit. `waitUntilExit` spins the caller's run loop and can
    /// miss the exit when called from a cooperative-pool thread.
    private let exited = DispatchSemaphore(value: 0)

    var pid: Int32 { process.processIdentifier }

    /// S04A2B2: how the helper ended (`signal N`, `exit status N`), once it has.
    var ending: String {
        guard !process.isRunning else { return "still running" }
        return process.terminationReason == .uncaughtSignal
            ? "signal \(process.terminationStatus)" : "exit status \(process.terminationStatus)"
    }

    init(helper: URL, arguments: [String]) throws {
        signal(SIGPIPE, SIG_IGN) // a write after the helper exits must fail, not kill
        process.executableURL = helper
        let exited = self.exited
        process.terminationHandler = { _ in exited.signal() }
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func writeFrame(_ body: Data) throws {
        var data = Data(count: 4)
        let length = UInt32(body.count)
        data[0] = UInt8(length >> 24); data[1] = UInt8(truncatingIfNeeded: length >> 16)
        data[2] = UInt8(truncatingIfNeeded: length >> 8); data[3] = UInt8(truncatingIfNeeded: length)
        try input.fileHandleForWriting.write(contentsOf: data + body)
    }

    /// The next frame body, or nil at a clean end of output.
    func readFrame() throws -> Data? {
        guard let header = try readExactly(4) else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard (1...70_000).contains(length), let body = try readExactly(length) else {
            throw SafeHostTransferError.helperFailed("malformed helper output")
        }
        return body
    }

    private func readExactly(_ count: Int) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = try output.fileHandleForReading.read(upToCount: count - data.count),
                  !chunk.isEmpty else {
                if data.isEmpty { return nil }
                throw SafeHostTransferError.helperFailed("truncated helper output")
            }
            data.append(chunk)
        }
        return data
    }

    /// Ends the helper and reaps it.
    func terminate() {
        let first = lock.withLock { () -> Bool in defer { finished = true }; return !finished }
        guard first else { return }
        try? input.fileHandleForWriting.close()
        // A receiving helper given EOF removes its staging and exits.
        if exited.wait(timeout: .now() + 2) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
        }
    }
}
