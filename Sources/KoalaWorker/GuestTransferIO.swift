import Containerization
import Foundation

/// Agent stdin: a pull-based stream with at most `capacity` bytes queued.
/// Producers wait for room instead of failing.
final class TransferAgentInput: ReaderStream, @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var chunks: [Data] = []
    private var queued = 0
    private var closed = false
    private var consumer: CheckedContinuation<Data?, Never>?
    private var producers: [CheckedContinuation<Void, Never>] = []

    init(capacity: Int = 1 << 20) { self.capacity = capacity }

    func stream() -> AsyncStream<Data> {
        AsyncStream(unfolding: { [self] in await next() })
    }

    func write(_ data: Data) async throws {
        while true {
            let accepted: Bool = try lock.withLock {
                guard !closed else { throw WorkerError.backend("transfer input closed") }
                guard queued == 0 || queued + data.count <= capacity else { return false }
                if let consumer {
                    self.consumer = nil
                    consumer.resume(returning: data)
                } else {
                    chunks.append(data); queued += data.count
                }
                return true
            }
            if accepted { return }
            await withCheckedContinuation { continuation in
                let wake = lock.withLock { () -> Bool in
                    if closed || queued == 0 || queued + data.count <= capacity { return true }
                    producers.append(continuation)
                    return false
                }
                if wake { continuation.resume() }
            }
        }
    }

    func close() {
        let (waiting, pending) = lock.withLock { () -> (CheckedContinuation<Data?, Never>?, [CheckedContinuation<Void, Never>]) in
            closed = true
            let waiting = chunks.isEmpty ? consumer : nil
            if waiting != nil { consumer = nil }
            defer { producers = [] }
            return (waiting, producers)
        }
        waiting?.resume(returning: nil)
        pending.forEach { $0.resume() }
    }

    private func next() async -> Data? {
        await withCheckedContinuation { continuation in
            let (value, ready, wake) = lock.withLock {
                () -> (Data?, Bool, [CheckedContinuation<Void, Never>]) in
                if !chunks.isEmpty {
                    let data = chunks.removeFirst(); queued -= data.count
                    defer { producers = [] }
                    return (data, true, producers)
                }
                if closed { return (nil, true, []) }
                consumer = continuation
                return (nil, false, [])
            }
            wake.forEach { $0.resume() }
            if ready { continuation.resume(returning: value) }
        }
    }
}

/// Agent stdout. `write` runs on Containerization's per-handle dispatch queue
/// and blocks while `slots` chunks are unread, which stops reading the guest
/// stream and pushes backpressure into the agent.
final class TransferAgentOutput: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private let slots: DispatchSemaphore
    private let stallSeconds: Double
    private let onStall: @Sendable () -> Void
    private var chunks: [Data] = []
    private var finished = false
    private var reader: CheckedContinuation<Data?, Never>?
    private var lastWrite = Date()

    init(slots: Int = 64, stallSeconds: Double = 120, onStall: @escaping @Sendable () -> Void) {
        self.slots = DispatchSemaphore(value: slots)
        self.stallSeconds = stallSeconds; self.onStall = onStall
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard slots.wait(timeout: .now() + stallSeconds) == .success else {
            onStall()
            throw WorkerError.backend("transfer output stalled")
        }
        let waiting = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            lastWrite = Date()
            if let reader {
                self.reader = nil
                return reader
            }
            chunks.append(data)
            return nil
        }
        if let waiting {
            slots.signal()
            waiting.resume(returning: data)
        }
    }

    func close() throws {}

    func read() async -> Data? {
        await withCheckedContinuation { continuation in
            let (value, ready) = lock.withLock { () -> (Data?, Bool) in
                if !chunks.isEmpty { return (chunks.removeFirst(), true) }
                if finished { return (nil, true) }
                reader = continuation
                return (nil, false)
            }
            if ready {
                if value != nil { slots.signal() }
                continuation.resume(returning: value)
            }
        }
    }

    /// True when nothing is queued and no write arrived for `seconds`.
    func isIdle(for seconds: Double) -> Bool {
        lock.withLock { chunks.isEmpty && Date().timeIntervalSince(lastWrite) >= seconds }
    }

    func finish() {
        let waiting = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            finished = true
            defer { reader = nil }
            return chunks.isEmpty ? reader : nil
        }
        waiting?.resume(returning: nil)
    }
}

/// Discards stderr beyond a small diagnostic prefix.
final class TransferAgentDiagnostics: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var stored = Data()
    func write(_ data: Data) throws {
        lock.withLock { if stored.count < 4096 { stored.append(data.prefix(4096 - stored.count)) } }
    }
    func close() throws {}
    var text: String { lock.withLock { String(decoding: stored, as: UTF8.self) } }
}

actor ContainerizationTransferProcess: GuestTransferProcess {
    private let process: LinuxProcess
    private let input: TransferAgentInput
    private let output: TransferAgentOutput
    private var exitStatus: Int32?
    private var ended = false
    private var waiters: [CheckedContinuation<Int32?, Never>] = []

    init(process: LinuxProcess, input: TransferAgentInput, output: TransferAgentOutput) {
        self.process = process; self.input = input; self.output = output
    }

    /// Waits for exit, lets the output drain until idle, then releases the process.
    func monitor() async {
        let status = try? await process.wait()
        for _ in 0..<600 where !output.isIdle(for: 1) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        output.finish()
        input.close()
        try? await process.delete()
        exitStatus = status?.exitCode
        ended = true
        let pending = waiters; waiters = []
        pending.forEach { $0.resume(returning: exitStatus) }
    }

    nonisolated func write(_ data: Data) async throws { try await input.write(data) }

    func closeInput() async {
        input.close()
        try? await process.closeStdin()
    }

    nonisolated func read() async throws -> Data? { await output.read() }

    func kill() async { try? await process.kill(.kill) }

    func wait() async -> Int32? {
        if ended { return exitStatus }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

/// Kills a stalled agent once its process wrapper exists.
final class TransferStallKiller: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () async -> Void)?
    private var fired = false

    func arm(_ action: @escaping @Sendable () async -> Void) {
        let fireNow = lock.withLock { () -> Bool in
            self.action = action
            return fired
        }
        if fireNow { Task { await action() } }
    }

    func fire() {
        let action = lock.withLock { () -> (@Sendable () async -> Void)? in
            fired = true
            return self.action
        }
        if let action { Task { await action() } }
    }
}
