import KoalaSystem
import Foundation
import KoalaClient

// W09A1: the attached execution loop. Workload bytes go to fd 1 and fd 2
// unchanged; everything the CLI says goes to stderr. Ctrl-C (pipes mode)
// cancels once; `Ctrl-]` `d` (PTY), SIGTERM or SIGHUP detach; a transport
// loss reattaches after the last sequence; an unresolved outcome exits 125
// with the execution ID.

/// The controlling terminal in raw mode, restored on every exit path.
final class RawTerminal {
    private var original = termios()
    private let descriptor: Int32
    private var active = false

    init?(descriptor: Int32) {
        self.descriptor = descriptor
        guard isatty(descriptor) == 1, tcgetattr(descriptor, &original) == 0 else { return nil }
        var raw = original
        cfmakeraw(&raw)
        guard tcsetattr(descriptor, TCSANOW, &raw) == 0 else { return nil }
        active = true
    }

    func restore() {
        guard active else { return }
        active = false
        _ = tcsetattr(descriptor, TCSANOW, &original)
    }

    deinit { restore() }
}

/// Cross-thread state shared by the event loop, the stdin thread and the
/// signal sources.
final class AttachShared: @unchecked Sendable {
    private let lock = NSLock()
    private var attachment: ExecutionAttachment?
    private var _detach = false
    private var _cancelled = false
    private var _stdinEOF = false
    private var _lastSequence: UInt64?
    private var _pty = false

    var current: ExecutionAttachment? {
        get { lock.withLock { attachment } }
        set { lock.withLock { attachment = newValue } }
    }
    var detachRequested: Bool { lock.withLock { _detach } }
    func requestDetach() { lock.withLock { _detach = true } }
    /// True the first time only: one remote cancel per invocation.
    func firstCancel() -> Bool { lock.withLock { let first = !_cancelled; _cancelled = true; return first } }
    /// True the first time only: `stdin_eof` is sent once.
    func firstStdinEOF() -> Bool { lock.withLock { let first = !_stdinEOF; _stdinEOF = true; return first } }
    var stdinEOFSent: Bool { lock.withLock { _stdinEOF } }
    /// The attachment is a raw PTY (set when raw mode is enabled).
    var pty: Bool {
        get { lock.withLock { _pty } }
        set { lock.withLock { _pty = newValue } }
    }
    var lastSequence: UInt64? {
        get { lock.withLock { _lastSequence } }
        set { lock.withLock { _lastSequence = newValue } }
    }
}

struct AttachLoop {
    let client: KoalaClient
    let executionID: String
    let runID: String
    /// This client is the stdin writer.
    let write: Bool
    /// Host stdin is forwarded (otherwise `stdin_eof` is sent at once).
    let interactive: Bool
    let resultFile: String?
    let json: Bool
    var cursor: UInt64?
    /// W14: where the execution's output goes, and whether the closing
    /// line is printed. A template's setup sends its output to stderr; its
    /// readiness checks are retried silently.
    var output: OutputRoute = .standard
    var quiet = false
    /// A manager restart with run recovery takes tens of seconds.
    static let reconnectWindow: TimeInterval = 60

    enum OutputRoute { case standard, standardError, discard }

    /// Writes one output channel's bytes along the route.
    private func deliver(_ channel: Int32, _ bytes: Data) -> Bool {
        switch output {
        case .standard: return Self.writeAll(channel, bytes)
        case .standardError: return Self.writeAll(2, bytes)
        case .discard: return true
        }
    }

    func run() async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let shared = AttachShared()
        shared.lastSequence = cursor
        var terminal: RawTerminal?
        defer { terminal?.restore() }
        let sources = installSignals(shared: shared)
        defer { for source in sources { source.cancel() } }
        var stdinThread: Thread?
        var lossBegan: Date?
        var attempt = 0
        while true {
            // C29: a stream that closes cleanly is reattached quietly; one
            // that fails says so (above) and that it reattaches.
            var failed = false
            if shared.detachRequested { return detached() }
            // Once stdin_eof has been sent there is nothing left to write, and
            // the worker admits no new writer for a closed stdin: reattach
            // read-only (output and the result still arrive).
            let wantsWrite = write && !shared.stdinEOFSent
            do {
                let attachment = try await client.attach(
                    executionID: executionID, runID: runID, write: wantsWrite, cursor: shared.lastSequence)
                shared.current = attachment
                lossBegan = nil; attempt = 0
                for try await event in attachment.events {
                    switch event {
                    case .attached(let mode, _):
                        if mode == "pty", terminal == nil, let raw = RawTerminal(descriptor: 0) {
                            terminal = raw; shared.pty = true
                            try? await attachment.send(.resize(columns: Self.size().columns, rows: Self.size().rows))
                        }
                        if wantsWrite {
                            if interactive {
                                if stdinThread == nil {
                                    stdinThread = startStdinThread(shared: shared, pty: terminal != nil)
                                }
                            } else if shared.firstStdinEOF() {
                                try? await attachment.send(.stdinEOF)
                            }
                        }
                    case .output(let channel, let sequence, let bytes):
                        shared.lastSequence = max(shared.lastSequence ?? 0, sequence)
                        if !deliver(channel == 2 ? 2 : 1, bytes) {
                            // A closed host pipe detaches; it never cancels.
                            shared.requestDetach()
                            try? await attachment.send(.detach)
                            await attachment.close()
                            return detached()
                        }
                    case .gap(let from, let through):
                        say("koala: output gap \(from)..\(through)")
                    case .result(let data):
                        await attachment.close()
                        return await finish(inBand: data, shared: shared)
                    case .error(let data):
                        say("koala: stream error \(TerminalText.escape(String(decoding: data, as: UTF8.self)))")
                    case .closed:
                        break
                    }
                    if shared.detachRequested {
                        try? await attachment.send(.detach)
                        await attachment.close()
                        return detached()
                    }
                }
                shared.current = nil
            } catch AttachError.refused(let status, let code, let message, let retryable) {
                shared.current = nil
                if let view = await durableTerminal() { return await finish(view: view, shared: shared) }
                // An unknown execution is final, and so is a refusal the
                // manager says retrying can't help (C49, #452: a run whose
                // journal can't be read). Anything else (a recovering
                // manager's STREAM_UNAVAILABLE, a stale run) is retried within
                // the window and otherwise ends as uncertain.
                if status == 404 || !retryable {
                    say("koala: cannot attach: \(TerminalText.escape(code)): \(TerminalText.escape(message))")
                    return uncertain()
                }
                say("koala: attach refused (\(status) \(TerminalText.escape(code))): \(TerminalText.escape(message))")
                failed = true
            } catch {
                shared.current = nil
                say("koala: stream lost: \(TerminalText.escape("\(error)"))")
                failed = true
            }
            if shared.detachRequested { return detached() }
            // The stream ended without a result: use the durable state if it
            // is terminal, otherwise reattach after the last sequence.
            if let view = await durableTerminal() { return await finish(view: view, shared: shared) }
            lossBegan = lossBegan ?? Date()
            if Date().timeIntervalSince(lossBegan!) > Self.reconnectWindow { return uncertain() }
            attempt += 1
            if failed { say("koala: reattaching to execution \(executionID) after sequence \(shared.lastSequence ?? 0)") }
            try? await Task.sleep(for: .milliseconds(min(250 * attempt, 2_000)))
        }
    }

    // MARK: Outcomes

    private func detached() -> Int32 {
        say("koala: detached; execution \(executionID) continues (koala attach \(executionID))")
        return 0
    }

    private func uncertain() -> Int32 {
        say("koala: outcome unknown for execution \(executionID); check with: koala execution inspect \(executionID)")
        return ExecutionExit.uncertain
    }

    private func durableTerminal() async -> [String: Any]? {
        guard let view = try? await client.execution(id: executionID),
              ["completed", "failed"].contains(view["state"] as? String ?? "") else { return nil }
        return view
    }

    /// The in-band result arrived. The shell exit follows the durable record,
    /// which may still be parked while an enforcement (cancel, deadline)
    /// completes and labels it; that takes seconds, not minutes. A record that
    /// never becomes terminal is reported as uncertain, never as the in-band
    /// object, so the exit code is always the durable result's.
    private func finish(inBand: Data, shared: AttachShared) async -> Int32 {
        for _ in 0..<300 {
            if let view = await durableTerminal() { return await finish(view: view, replay: false) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let object = (try? JSONSerialization.jsonObject(with: inBand)) as? [String: Any] ?? [:]
        say("koala: the worker reported \(TerminalText.escape("\(object["reason"] ?? "a result")")) but the durable record is not terminal")
        return uncertain()
    }

    /// Finishes from the durable record. When nothing was streamed in this
    /// invocation (the execution ended before any attach could succeed, as a
    /// short job's does once its disposable VM is gone), the retained output
    /// is replayed from the log spool first.
    private func finish(view: [String: Any], shared: AttachShared) async -> Int32 {
        await finish(view: view, replay: shared.lastSequence == nil)
    }

    private func finish(view: [String: Any], replay: Bool) async -> Int32 {
        if replay, let vmID = view["vmId"] as? String { await replayRetainedOutput(vmID: vmID) }
        if let resultFile {
            do { try Self.writeResultFile(resultFile, view) }
            catch { say("koala: cannot write result file: \(TerminalText.escape("\(error)"))") }
        }
        let code = ExecutionExit.code(result: view)
        if !json && !quiet && ExecutionNotice.showsOutcome(stderrIsTerminal: isatty(2) == 1, code: code) {
            say("koala: execution \(executionID) \(TerminalText.escape("\(view["reason"] ?? "unknown")")) (exit \(code))")
        }
        return code
    }

    /// The retained stdout/stderr of a terminal execution (W08), byte for
    /// byte to fd 1 and fd 2, in order; a gap is noted on stderr. The
    /// durable result can be recorded before the spool has ingested the last
    /// output, so pages are read until the stream reports `complete`
    /// (W09B1), within a bounded wait.
    private func replayRetainedOutput(vmID: String) async {
        var query = ["runId": runID, "executionId": executionID]
        let deadline = Date().addingTimeInterval(Self.replayWait)
        while true {
            let page: [String: Any]
            do { page = try await client.logsPage(vmID: vmID, query: query) } catch {
                guard Date() < deadline else { say("koala: retained output is unavailable"); return }
                try? await Task.sleep(for: .milliseconds(200)); continue
            }
            let entries = page["entries"] as? [[String: Any]] ?? []
            for entry in entries {
                if let gap = entry["gap"] as? [String: Any] {
                    say("koala: output gap (\(TerminalText.escape("\(gap["reason"] ?? "unknown")")))"); continue
                }
                guard let encoded = entry["data"] as? String, let data = Data(base64Encoded: encoded) else { continue }
                guard deliver(entry["channel"] as? String == "stderr" ? 2 : 1, data) else { return }
            }
            if let cursor = page["cursor"] as? String { query["cursor"] = cursor }
            if page["complete"] as? Bool == true { return }
            if entries.isEmpty {
                guard Date() < deadline else { say("koala: retained output may be incomplete"); return }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// How long a replay waits for the spool to finish ingesting.
    static let replayWait: TimeInterval = 30

    /// Mode 0600, written beside the destination and renamed over it.
    static func writeResultFile(_ path: String, _ view: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: view, options: [.sortedKeys, .withoutEscapingSlashes])
        let destination = URL(fileURLWithPath: path)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        var written = 0
        let bytes = [UInt8](data) + [0x0a]
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress!.advanced(by: written), bytes.count - written) }
            guard count > 0 else { unlink(temporary.path); throw POSIXError(.EIO) }
            written += count
        }
        guard fsync(descriptor) == 0, rename(temporary.path, destination.path) == 0 else {
            unlink(temporary.path); throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: Host I/O

    /// Writes every byte to a descriptor; false when the peer is gone.
    static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { LibC.write(descriptor, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
            if count > 0 { offset += count; continue }
            if count < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }

    static func size() -> (columns: Int, rows: Int) {
        var window = winsize()
        guard ioctl(1, UInt(TIOCGWINSZ), &window) == 0 else { return (80, 24) }  // L01C4: Int32 in Glibc
        return (max(1, min(Int(window.ws_col), 4096)), max(1, min(Int(window.ws_row), 4096)))
    }

    /// Reads host stdin in ≤ 64 KiB chunks and forwards it to the current
    /// attachment; in PTY mode the detach escape is filtered out.
    private func startStdinThread(shared: AttachShared, pty: Bool) -> Thread {
        let thread = Thread {
            var escape = DetachEscape()
            var buffer = [UInt8](repeating: 0, count: ExecutionAttachment.maximumStdinFrameBytes)
            while !shared.detachRequested {
                let count = buffer.withUnsafeMutableBytes { LibC.read(0, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                if count <= 0 {
                    // Host input ended: EOF is the user's explicit end of input.
                    if shared.firstStdinEOF() { try? shared.current?.sendBlocking(.stdinEOF) }
                    return
                }
                var bytes = Array(buffer[0..<count])
                if pty {
                    let (forward, detach) = escape.feed(bytes)
                    bytes = forward
                    if detach {
                        shared.requestDetach()
                        if !bytes.isEmpty { try? shared.current?.sendStdin(Data(bytes)) }
                        try? shared.current?.sendBlocking(.detach)
                        return
                    }
                }
                if !bytes.isEmpty { try? shared.current?.sendStdin(Data(bytes)) }
            }
        }
        thread.name = "koala-stdin"
        thread.start()
        return thread
    }

    /// SIGINT cancels once (pipes mode only: a raw PTY delivers 0x03 as
    /// input), SIGTERM/SIGHUP detach, SIGWINCH resizes.
    private func installSignals(shared: AttachShared) -> [DispatchSourceSignal] {
        var sources: [DispatchSourceSignal] = []
        for (number, action) in [
            (SIGINT, { @Sendable () -> Void in
                guard !shared.pty, shared.firstCancel() else { return }
                let client = self.client, id = self.executionID
                say("koala: cancelling execution \(id)")
                Task.detached { _ = try? await client.cancelExecution(id: id, idempotencyKey: UUID().uuidString.lowercased()) }
            }),
            (SIGTERM, { @Sendable in shared.requestDetach(); try? shared.current?.sendBlocking(.detach) }),
            (SIGHUP, { @Sendable in shared.requestDetach(); try? shared.current?.sendBlocking(.detach) }),
            (SIGWINCH, { @Sendable () -> Void in
                guard shared.pty else { return }
                let size = Self.size()
                try? shared.current?.sendBlocking(.resize(columns: size.columns, rows: size.rows))
            }),
        ] as [(Int32, @Sendable () -> Void)] {
            sources.append(installSignalSource(number, handler: action))
        }
        return sources
    }
}
