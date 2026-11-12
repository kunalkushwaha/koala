import Foundation
import KoalaAPI
import KoalaCore
import KoalaLogs
import KoalaManager

// W08A2: execution output reaches the spool with or without an attached API
// client. The ingestor is a read-only worker-stream subscriber: it never
// takes the writer role or touches the lifecycle control channel, and it
// offers to the spool without waiting.

/// Opens a read-only worker stream for one execution.
public protocol ExecutionStreamOpening: Sendable {
    func open(vmID: String, runID: String, executionID: String,
              afterSequence: UInt64?) async throws -> any LocalWebSocketSession
}

public struct LifecycleExecutionStreamOpener: ExecutionStreamOpening {
    private let lifecycle: LifecycleManager
    private let streams: any WorkerStreamConnecting

    public init(lifecycle: LifecycleManager,
                streams: any WorkerStreamConnecting = UnixWorkerStreamClient()) {
        self.lifecycle = lifecycle; self.streams = streams
    }

    public func open(vmID: String, runID: String, executionID: String,
                     afterSequence: UInt64?) async throws -> any LocalWebSocketSession {
        try await lifecycle.withReadyWorker(vmID: vmID, runID: runID) { [streams] _, _, handle in
            try await streams.connect(handle, executionID: executionID,
                                      afterSequence: afterSequence, wantsWrite: false)
        }
    }
}

public struct ExecutionIngestionReport: Equatable, Sendable {
    public var bytesOffered = 0
    public var framesOffered = 0
    public var sourceGaps = 0
    public var executionsCompleted = 0
    public var failures = 0
}

public actor ExecutionLogIngestor: TerminalOutputDraining {
    private let store: StateStore
    private let spool: LogSpool
    private let opener: any ExecutionStreamOpening
    private let direct: any WorkerStreamConnecting
    private let maximumPollsPerExecution: Int
    private let maximumExecutionsPerTick: Int
    /// Executions fully ingested by this process.
    private var finished: Set<String> = []
    /// The highest frame sequence offered by this process, per stream.
    private var offered: [String: Int64] = [:]

    public init(store: StateStore, spool: LogSpool, opener: any ExecutionStreamOpening,
                direct: any WorkerStreamConnecting = UnixWorkerStreamClient(),
                maximumPollsPerExecution: Int = 4, maximumExecutionsPerTick: Int = 32) {
        self.store = store; self.spool = spool; self.opener = opener; self.direct = direct
        self.maximumPollsPerExecution = max(1, maximumPollsPerExecution)
        self.maximumExecutionsPerTick = max(1, maximumExecutionsPerTick)
    }

    @discardableResult
    public func tick() async -> ExecutionIngestionReport {
        var report = ExecutionIngestionReport()
        guard let runs = try? await store.recoveryInventory() else { report.failures += 1; return report }
        var visited = 0
        for item in runs where [.running, .degraded].contains(item.vm.observedState) {
            // C44 (#435): only unfinished executions are loaded, so a tick's
            // cost doesn't grow with the run's finished ones.
            guard let ids = try? await store.executionIDs(runID: item.run.id) else {
                report.failures += 1; continue
            }
            for id in ids where !finished.contains(id) {
                guard visited < maximumExecutionsPerTick else { return report }
                visited += 1
                guard let execution = try? await store.execution(id: id) else {
                    report.failures += 1; continue
                }
                do {
                    try await ingest(execution, report: &report) { [opener] after in
                        try await opener.open(vmID: execution.vmID, runID: execution.runID,
                                              executionID: execution.id, afterSequence: after)
                    }
                } catch { report.failures += 1 }
            }
        }
        return report
    }

    /// Before a primary-terminal stop: ingest the run's executions through
    /// the caller's worker handle until each delivers its result, or until
    /// the deadline. Called inside the lifecycle mutation, so it connects
    /// directly rather than through `withReadyWorker`.
    public func drain(vmID: String, runID: String, handle: ManagedWorkerHandle,
                      deadline: Duration) async {
        let end = ContinuousClock.now + deadline
        var report = ExecutionIngestionReport()
        while ContinuousClock.now < end {
            guard let executions = try? await store.executions(runID: runID) else { return }
            let pending = executions.filter { !finished.contains($0.id) }
            if pending.isEmpty { return }
            for execution in pending {
                _ = try? await ingest(execution, report: &report) { [direct] after in
                    try await direct.connect(handle, executionID: execution.id,
                                             afterSequence: after, wantsWrite: false)
                }
            }
            if executions.allSatisfy({ finished.contains($0.id) }) { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func ingest(
        _ execution: ExecutionSnapshot, report: inout ExecutionIngestionReport,
        open: @Sendable (UInt64?) async throws -> any LocalWebSocketSession
    ) async throws {
        let existing = try await store.logStreams(runID: execution.runID, executionID: execution.id)
        var cursors: [LogChannel: Int64] = [:]
        for stream in existing {
            cursors[stream.channel] = max(stream.sourceCursor, offered[stream.id] ?? 0)
        }
        let start = cursors.values.min() ?? 0
        let session = try await open(start > 0 ? UInt64(start) : nil)
        var streams: [LogChannel: LogStreamRecord] = [:]
        do {
            let channels = try Self.channels(try await session.attached())
            for channel in channels {
                let stream = try await spool.createStream(
                    vmID: execution.vmID, runID: execution.runID,
                    executionID: execution.id, channel: channel)
                streams[channel] = stream
                cursors[channel] = max(cursors[channel] ?? 0, stream.sourceCursor,
                                       offered[stream.id] ?? 0)
            }
            var done = false
            for _ in 0..<maximumPollsPerExecution where !done {
                let frames = try await session.poll()
                if frames.isEmpty { break }
                var chunks: [LogChannel: (Data, Int64)] = [:]
                for frame in frames {
                    switch try Self.decode(frame) {
                    case .output(let channel, let sequence, let bytes):
                        guard streams[channel] != nil else { throw IngestError.hostile }
                        // Frames already committed or offered are skipped.
                        guard sequence > cursors[channel] ?? 0 else { continue }
                        // An offer stays within one record so that it
                        // commits atomically with its cursor.
                        if let pending = chunks[channel],
                           pending.0.count + bytes.count > LogRecordCodec.maximumPayloadBytes {
                            offer(&chunks, streams: streams, report: &report, only: channel)
                        }
                        var chunk = chunks[channel] ?? (Data(), 0)
                        chunk.0.append(bytes); chunk.1 = sequence
                        chunks[channel] = chunk
                        cursors[channel] = sequence
                        report.framesOffered += 1
                    case .gap(let through):
                        // Output before the gap goes first, then the gap on
                        // every channel (the lost bytes' channel is unknown).
                        offer(&chunks, streams: streams, report: &report)
                        for (channel, stream) in streams where through > cursors[channel] ?? 0 {
                            spool.sourceGap(streamID: stream.id, through: through)
                            offered[stream.id] = through
                            cursors[channel] = through
                            report.sourceGaps += 1
                        }
                    case .result:
                        done = true
                    }
                }
                offer(&chunks, streams: streams, report: &report)
                // Channels without newer frames have nothing up to the
                // highest sequence seen; advancing them keeps the next
                // resume point from falling back to their old cursor.
                let seen = cursors.values.max() ?? 0
                for (channel, stream) in streams where (cursors[channel] ?? 0) < seen {
                    spool.advance(streamID: stream.id, to: seen)
                    cursors[channel] = seen
                    offered[stream.id] = max(offered[stream.id] ?? 0, seen)
                }
            }
            await session.detach()
            if done {
                // Everything offered is committed before the streams close.
                await spool.flush()
                for stream in streams.values { try await spool.markTerminal(streamID: stream.id) }
                finished.insert(execution.id)
                report.executionsCompleted += 1
            }
        } catch {
            await session.detach()
            throw error
        }
    }

    private func offer(_ chunks: inout [LogChannel: (Data, Int64)],
                       streams: [LogChannel: LogStreamRecord],
                       report: inout ExecutionIngestionReport, only: LogChannel? = nil) {
        for (channel, chunk) in chunks.sorted(by: { $0.key.code < $1.key.code })
        where only == nil || only == channel {
            guard let stream = streams[channel], !chunk.0.isEmpty else { continue }
            spool.offer(streamID: stream.id, bytes: chunk.0, sourceCursor: chunk.1)
            offered[stream.id] = max(offered[stream.id] ?? 0, chunk.1)
            report.bytesOffered += chunk.0.count
            chunks[channel] = nil
        }
    }

    // MARK: Worker stream frames

    enum IngestError: Error { case hostile }

    enum Frame: Equatable {
        case output(LogChannel, Int64, Data)
        case gap(through: Int64)
        case result
    }

    static func channels(_ attached: LocalWebSocketOutbound) throws -> [LogChannel] {
        guard case .text(let data) = attached,
              let object = try? BoundedJSON.object(data) as? [String: Any],
              object["type"] as? String == "attached" else { throw IngestError.hostile }
        switch object["mode"] as? String {
        case "pipes": return [.stdout, .stderr]
        case "pty": return [.pty]
        default: throw IngestError.hostile
        }
    }

    /// Decodes one worker-stream frame; anything malformed fails closed.
    static func decode(_ frame: LocalWebSocketOutbound) throws -> Frame {
        switch frame {
        case .binary(let data):
            guard data.count > 9, data.count <= 9 + (64 << 10) else { throw IngestError.hostile }
            let bytes = [UInt8](data)
            let channel: LogChannel
            switch bytes[0] {
            case 1: channel = .stdout
            case 2: channel = .stderr
            case 3: channel = .pty
            default: throw IngestError.hostile
            }
            let sequence = bytes[1..<9].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard sequence > 0, sequence <= UInt64(Int64.max) else { throw IngestError.hostile }
            return .output(channel, Int64(sequence), Data(bytes[9...]))
        case .text(let data):
            guard data.count <= 64 << 10,
                  let object = try? BoundedJSON.object(data) as? [String: Any],
                  let type = object["type"] as? String else { throw IngestError.hostile }
            switch type {
            case "gap":
                guard let through = (object["through"] as? NSNumber)?.int64Value, through > 0 else {
                    throw IngestError.hostile
                }
                return .gap(through: through)
            case "execution_result": return .result
            default: throw IngestError.hostile
            }
        }
    }
}
