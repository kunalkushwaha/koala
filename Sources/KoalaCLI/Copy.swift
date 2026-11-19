import KoalaSystem
import Foundation
import KoalaClient
import KoalaCore
import KoalaTransferHost

// W09A2B: `koala cp SRC DST` (a tree, or since W04C a single file). Host files are read and written only by the
// `koala-transfer` helper (SafeHostTransfer); the manager sees the guest
// path alone. See docs/tasks/W09A2B.md for the flow.

enum CopyOutcome: Sendable {
    case completed
    /// A `TRANSFER_*` or API code; `local` when the host side failed. A
    /// reason says what happened and what to do (S04A2B2).
    case failed(code: String, local: Bool, reason: String? = nil)
}

extension Runner {
    static let copyLimits = FileTransferLimits(maxEntries: 100_000, maxTotalBytes: 16 << 30,
                                               maxEntryBytes: 16 << 30)

    /// `koala cp [--replace] [--transfer-helper PATH] [--json] SRC DST`
    func copy() async throws -> Int32 {
        let sides = try CopySide.pair(command.arguments[0], command.arguments[1])
        let helper: URL
        do {
            helper = try TransferHelperTrust.locate(
                explicit: command.transferHelper, executable: Bundle.main.executablePath ?? CommandLine.arguments[0])
        } catch let refusal as TransferHelperTrust.Refusal {
            switch refusal {
            case .missing(let reason), .untrusted(let reason):
                say("koala: refusing the transfer helper: \(TerminalText.escape(reason))")
            }
            return 1
        }
        let hostPath = sides.host.hasPrefix("/") ? sides.host
            : FileManager.default.currentDirectoryPath + "/" + sides.host
        do {
            if sides.toGuest {
                // A directory tree or a single file (W04C); the helper refuses other types.
                _ = try SafeHostTransfer.canonicalSource(hostPath)
            } else {
                _ = try SafeHostTransfer.canonicalDestination(hostPath)
            }
        } catch {
            say("koala: \(sides.toGuest ? "no host source at" : "cannot create a host destination at") " +
                TerminalText.escape(sides.host))
            return 1
        }
        let id = try await resolve(sides.vm)
        let (vm, _) = try await client.inspectVM(id: id)
        guard ["Running", "Degraded"].contains(vm["observedState"] as? String ?? ""),
              let runID = vm["currentRunId"] as? String else {
            say("koala: the VM is not running (\(TerminalText.escape("\(vm["observedState"] ?? "-")")))"); return 1
        }
        let limits = Self.copyLimits
        let replacement: FileTransferReplacement = command.replace ? .replace : .failIfExists
        let body: [String: Any] = [
            "runId": runID, "direction": sides.toGuest ? "to-guest" : "from-guest",
            "guestPath": sides.guestPath, "replacement": replacement.rawValue,
            "limits": ["maxEntries": limits.maxEntries, "maxTotalBytes": limits.maxTotalBytes,
                       "maxEntryBytes": limits.maxEntryBytes],
        ]
        if interrupt.raised { return 130 }
        guard let created = try await submitOnce({ try await client.createFileTransfer(vmID: id, body: body, idempotencyKey: $0) }),
              let transferID = created["transferId"] as? String else { return 3 }
        // C29: on a terminal, the person sees progress and the result; the
        // transfer's ID and manifest are in --json. Scripts see every line.
        if !CopyProgress.onTerminal { say("transfer \(TerminalText.escape(transferID))") }
        let safe = SafeHostTransfer(helper: helper, stateDirectory: CopySession.stateDirectory)
        // S04A2B2: commit records earlier CLIs left (each a finished pull's).
        safe.sweepCommitted()
        let session = CopySession(
            client: client, transferID: transferID, runID: runID, safe: safe,
            hostPath: hostPath, replacement: replacement, limits: limits)
        defer { safe.forget(transferID: transferID) }
        let outcome: CopyOutcome? = await withTaskGroup(of: CopyOutcome?.self) { group in
            group.addTask { await session.run(toGuest: sides.toGuest) }
            group.addTask {
                while !interrupt.raised, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        CopyProgress.finish()
        guard let outcome else {
            say("koala: cancelling transfer \(TerminalText.escape(transferID))")
            do { _ = try await client.cancelFileTransfer(id: transferID) }
            catch let error as KoalaClientError { say("koala: the cancel request failed: \(describe(error))") }
            catch { say("koala: the cancel request failed: \(TerminalText.escape("\(error)"))") }
            await session.abandon()
            return 130
        }
        let view = (try? await client.fileTransfer(id: transferID)) ?? [:]
        switch outcome {
        case .completed:
            // S04A2B2: the digest on its own line keeps both within 100 columns.
            let entries = view["acknowledgedEntries"] as? Int
            say("copied \(entries.map(String.init) ?? "-") \(entries == 1 ? "entry" : "entries"), \(view["acknowledgedBytes"] ?? "-") bytes")
            if !CopyProgress.onTerminal { say("  manifest \(TerminalText.escape("\(view["manifestDigest"] ?? "-")"))") }
            if command.json { emit(jsonText(view)) }
            return 0
        case .failed(let code, let local, var reason):
            if reason == nil, !local, code == "TRANSFER_IO" { reason = CopyText.guestIO(vm: sides.vm, toGuest: sides.toGuest) }
            for line in OperationText.line(
                "koala: the copy failed: \(TerminalText.escape(code))\(local ? " (host)" : "")", reason: reason) {
                say(line)
            }
            if command.json { emit(jsonText(view)) }
            return 1
        }
    }
}

/// One transfer's stream and host helper. `abandon` releases both; it is
/// safe to call while `run` is unwinding.
final class CopySession: @unchecked Sendable {
    static var stateDirectory: URL {
        #if os(Linux)
        // L21 (#509): `$XDG_DATA_HOME/koala/cli-transfers` on Linux.
        UserDataDirectory.koala().appendingPathComponent("cli-transfers", isDirectory: true)
        #else
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Koala/cli-transfers", isDirectory: true)
        #endif
    }
    /// A lost to-guest stream is reattached within this window.
    static let reattachWindow: TimeInterval = 60

    let client: KoalaClient
    let transferID: String
    let runID: String
    let safe: SafeHostTransfer
    let hostPath: String
    let replacement: FileTransferReplacement
    let limits: FileTransferLimits
    private let lock = NSLock()
    private var stream: TransferStream?
    private var sink: HostTransferSink?
    private var lastProgress = Date.distantPast

    init(client: KoalaClient, transferID: String, runID: String, safe: SafeHostTransfer,
         hostPath: String, replacement: FileTransferReplacement, limits: FileTransferLimits) {
        self.client = client; self.transferID = transferID; self.runID = runID; self.safe = safe
        self.hostPath = hostPath; self.replacement = replacement; self.limits = limits
    }

    func run(toGuest: Bool) async -> CopyOutcome? {
        do {
            return try await toGuest ? push() : pull()
        } catch is CancellationError {
            return nil
        } catch SafeHostTransferError.helperFailed(let how) {
            // S04A2B2: the host helper died. Nothing it was writing was kept
            // (a pull's helper that had published completed instead).
            if Task.isCancelled { return nil }
            _ = try? await client.cancelFileTransfer(id: transferID)
            await abandon()
            return .failed(code: "TRANSFER_HELPER_FAILED", local: true, reason:
                "the transfer helper stopped (\(how)); "
                + (toGuest ? "nothing in the VM was changed" : "the host destination was not changed")
                + "; run the command again")
        } catch {
            if Task.isCancelled { return nil }
            // The host side failed: end the server's transfer too, then report it.
            _ = try? await client.cancelFileTransfer(id: transferID)
            await abandon()
            return await ledgerOutcome(fallback: "\(error)")
        }
    }

    func abandon() async {
        let (stream, sink) = lock.withLock { (self.stream, self.sink) }
        await sink?.cancel()
        await stream?.close()
    }

    // MARK: Host → guest

    private func push() async throws -> CopyOutcome? {
        var lostAt: Date?
        while true {
            if let lostAt, Date().timeIntervalSince(lostAt) > Self.reattachWindow {
                return await ledgerOutcome(fallback: "TRANSFER_CHANNEL_LOST")
            }
            let stream = try await open()
            let attached = try await awaitAttached(stream)
            var filter = TransferResumeFilter(
                acknowledgedEntries: (attached["acknowledgedEntries"] as? NSNumber)?.int64Value ?? 0,
                acknowledgedBytes: (attached["acknowledgedBytes"] as? NSNumber)?.int64Value ?? 0)
            var sent = 0
            do {
                for try await frame in try safe.send(from: hostPath, limits: limits, transferID: transferID) {
                    try Task.checkCancellation()
                    guard let frame = filter.next(frame) else { continue }
                    if case .content = frame, let data = frame.encodedContent() {
                        try await stream.sendBinary(data)
                    } else if let data = try frame.encodedMetadata() {
                        try await stream.sendText(data)
                    }
                    sent += 1
                    report(frame)
                }
            } catch SafeHostTransferError.refused(let code) {
                _ = try? await client.cancelFileTransfer(id: transferID)
                await stream.close()
                return .failed(code: code, local: true)
            } catch is AttachError {
                // The stream was lost while sending; the ledger decides below.
            }
            if let end = try await awaitEnd(stream) { return end }
            try Task.checkCancellation()
            // Lost: a live transfer is reattached and resumed; a terminal one is the outcome.
            let view = try await client.fileTransfer(id: transferID)
            if let terminal = Self.terminal(view) { return terminal }
            await stream.close()
            CopyProgress.clear()
            say("koala: the transfer stream was lost; reattaching")
            lostAt = lostAt ?? Date()
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: Guest → host

    private func pull() async throws -> CopyOutcome? {
        let stream = try await open()
        _ = try await awaitAttached(stream)
        let sink = try safe.receive(into: hostPath, replacement: replacement, limits: limits,
                                    transferID: transferID)
        lock.withLock { self.sink = sink }
        while true {
            let message = try await stream.receive()
            try Task.checkCancellation()
            let frame: TransferFrame
            switch message {
            case .binary(let data):
                frame = try TransferFrame.decodeContent(data)
            case .text(let data):
                if let decoded = try? TransferFrame.decodeMetadata(data) {
                    // The server's `error` also decodes as a frame; it ends the copy.
                    if case .error(let code) = decoded {
                        await sink.cancel()
                        return .failed(code: code, local: false)
                    }
                    frame = decoded
                } else {
                    let object = (try? BoundedJSON.object(data)) as? [String: Any]
                    if object?["kind"] as? String == "error" {
                        await sink.cancel()
                        return .failed(code: object?["code"] as? String ?? "TRANSFER_FAILED", local: false)
                    }
                    continue
                }
            case .closed:
                // A from-guest stream cannot resume: only the staging tree is removed.
                await sink.cancel()
                return await ledgerOutcome(fallback: "TRANSFER_CHANNEL_LOST")
            }
            let reply: TransferFrame
            do {
                reply = try await sink.accept(frame)
            } catch SafeHostTransferError.refused(let code) {
                _ = try? await client.cancelFileTransfer(id: transferID)
                await stream.close()
                return .failed(code: code, local: true)
            }
            report(frame)
            if let data = try reply.encodedMetadata() { try await stream.sendText(data) }
            if case .manifestAck = reply {
                if sink.completedByRecovery {
                    CopyProgress.clear()
                    say("koala: the transfer helper stopped after publishing; the copy is complete")
                }
                if let end = try await awaitEnd(stream) { return end }
                return await ledgerOutcome(fallback: "TRANSFER_CHANNEL_LOST")
            }
        }
    }

    // MARK: Stream helpers

    /// Opens the stream, retrying a busy server or a lost connection for up
    /// to the reattach window.
    private func open() async throws -> TransferStream {
        let deadline = Date().addingTimeInterval(Self.reattachWindow)
        while true {
            try Task.checkCancellation()
            do {
                let stream = try await client.openTransferStream(transferID: transferID, runID: runID)
                lock.withLock { self.stream = stream }
                return stream
            } catch AttachError.refused(let status, let code, let message, _) {
                guard code == "TRANSFER_BUSY" || code == "TRANSFER_ATTACHED", Date() < deadline else {
                    throw KoalaClientError.api(status: status, code: code, message: message, retryable: false,
                                               requestID: nil, details: [:])
                }
            } catch AttachError.transport {
                guard Date() < deadline else { throw KoalaClientError.unavailable("the transfer stream") }
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func awaitAttached(_ stream: TransferStream) async throws -> [String: Any] {
        while true {
            guard case .text(let data) = try await stream.receive() else {
                throw AttachError.protocolViolation("the stream ended before attached")
            }
            let object = (try? BoundedJSON.object(data)) as? [String: Any] ?? [:]
            switch object["kind"] as? String {
            case "attached":
                return object
            case "error":
                throw KoalaClientError.api(status: 409, code: object["code"] as? String ?? "TRANSFER_FAILED",
                                           message: "the transfer was refused", retryable: false,
                                           requestID: nil, details: [:])
            default: continue
            }
        }
    }

    /// `completed` or `error`; nil when the stream ended without either.
    private func awaitEnd(_ stream: TransferStream) async throws -> CopyOutcome? {
        while true {
            let message: TransferStreamMessage
            do { message = try await stream.receive() } catch is AttachError { return nil }
            guard case .text(let data) = message else {
                if case .closed = message { return nil }
                continue
            }
            let object = (try? BoundedJSON.object(data)) as? [String: Any] ?? [:]
            switch object["kind"] as? String {
            case "completed": return .completed
            case "error": return .failed(code: object["code"] as? String ?? "TRANSFER_FAILED", local: false)
            default: continue
            }
        }
    }

    /// The durable record's outcome, waiting briefly for it to settle.
    private func ledgerOutcome(fallback: String) async -> CopyOutcome {
        for _ in 0..<120 {
            if let view = try? await client.fileTransfer(id: transferID), let terminal = Self.terminal(view) {
                return terminal
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return .failed(code: fallback, local: false)
    }

    static func terminal(_ view: [String: Any]) -> CopyOutcome? {
        switch view["state"] as? String {
        case "completed": return .completed
        case "failed", "cancelled": return .failed(code: view["errorCode"] as? String ?? "TRANSFER_FAILED", local: false)
        default: return nil
        }
    }

    /// A progress line on stderr at most twice a second.
    private func report(_ frame: TransferFrame) {
        guard case .content(let offset, _, let bytes) = frame else { return }
        let now = Date()
        guard now.timeIntervalSince(lastProgress) >= 0.5 else { return }
        lastProgress = now
        CopyProgress.show(offset + Int64(bytes.count))
    }
}

/// C29: `koala cp`'s progress. On a terminal it is one line, rewritten in
/// place and cleared before anything else is printed; otherwise a
/// `progress N bytes` line each time (S04A1's harness reads them).
enum CopyProgress {
    static let onTerminal = isatty(2) == 1
    nonisolated(unsafe) private static var shown = false
    /// C32A: set by `clear`; a report still in flight afterwards (the
    /// cancelled transfer task) would print on the result's line.
    nonisolated(unsafe) private static var ended = false
    private static let lock = NSLock()

    static func show(_ bytes: Int64) {
        guard onTerminal else { say("progress \(bytes) bytes"); return }
        lock.withLock {
            guard !ended else { return }
            writeError(Data("\r\u{1b}[Kcopying: \(bytes) bytes".utf8))
            shown = true
        }
    }

    /// Clears the progress line; more may follow (a reattach).
    static func clear() {
        lock.withLock {
            guard shown else { return }
            writeError(Data("\r\u{1b}[K".utf8))
            shown = false
        }
    }

    /// Clears it for good, before the result: nothing is shown after it.
    static func finish() {
        lock.withLock {
            ended = true
            guard shown else { return }
            writeError(Data("\r\u{1b}[K".utf8))
            shown = false
        }
    }
}
