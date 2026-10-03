import Containerization
import Foundation

enum GuestExecutionIOError: Error, Equatable {
    case inputClosed
    case inputBackpressure
    case outputBackpressure
    case outputFailed
}

final class GuestExecutionInput: ReaderStream, @unchecked Sendable {
    private let lock = NSLock()
    private let value: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var closed = false

    init(elementLimit: Int = 16) {
        (value, continuation) = AsyncStream.makeStream(
            of: Data.self, bufferingPolicy: .bufferingOldest(elementLimit))
    }

    func stream() -> AsyncStream<Data> { value }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let result = lock.withLock { () -> AsyncStream<Data>.Continuation.YieldResult in
            guard !closed else { return .terminated }
            return continuation.yield(data)
        }
        switch result {
        case .enqueued: return
        case .dropped: throw GuestExecutionIOError.inputBackpressure
        case .terminated: throw GuestExecutionIOError.inputClosed
        @unknown default: throw GuestExecutionIOError.inputClosed
        }
    }

    @discardableResult
    func finish() -> Bool {
        let shouldFinish = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldFinish { continuation.finish() }
        return shouldFinish
    }
}

final class GuestExecutionOutputPump: @unchecked Sendable {
    private struct Pending {
        let channel: ExecutionStreamChannel
        let data: Data
    }

    private struct State {
        var pending: [Pending] = []
        var head = 0
        var queuedBytes = 0
        var draining = false
        var failed = false
        var failureReported = false
        var waiters: [CheckedContinuation<Void, Error>] = []
    }

    final class ChannelWriter: Writer, @unchecked Sendable {
        private let pump: GuestExecutionOutputPump
        private let channel: ExecutionStreamChannel

        fileprivate init(pump: GuestExecutionOutputPump, channel: ExecutionStreamChannel) {
            self.pump = pump; self.channel = channel
        }

        func write(_ data: Data) throws { try pump.enqueue(channel: channel, data: data) }
        func close() throws {}
    }

    private let lock = NSLock()
    private var state = State()
    private let executionID: String
    private let hub: ExecutionStreamHub
    private let byteLimit: Int
    private let failureHandler: @Sendable (String) async -> Void

    init(
        executionID: String, hub: ExecutionStreamHub, byteLimit: Int = 1 << 20,
        failureHandler: @escaping @Sendable (String) async -> Void
    ) {
        self.executionID = executionID; self.hub = hub; self.byteLimit = byteLimit
        self.failureHandler = failureHandler
    }

    func writer(channel: ExecutionStreamChannel) -> ChannelWriter {
        ChannelWriter(pump: self, channel: channel)
    }

    func flush() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let disposition = lock.withLock { () -> Int in
                if state.failed { return 1 }
                if !state.draining && state.head == state.pending.count { return 2 }
                state.waiters.append(continuation)
                return 0
            }
            if disposition == 1 {
                continuation.resume(throwing: GuestExecutionIOError.outputFailed)
            } else if disposition == 2 {
                continuation.resume()
            }
        }
    }

    private func enqueue(channel: ExecutionStreamChannel, data: Data) throws {
        guard !data.isEmpty else { return }
        var startDrain = false
        var overflow = false
        try lock.withLock {
            guard !state.failed else { throw GuestExecutionIOError.outputFailed }
            guard data.count <= byteLimit - state.queuedBytes else {
                state.failed = true
                overflow = true
                return
            }
            state.pending.append(Pending(channel: channel, data: data))
            state.queuedBytes += data.count
            if !state.draining {
                state.draining = true
                startDrain = true
            }
        }
        if overflow {
            completeFailure(reason: "bounded output queue overflow")
            throw GuestExecutionIOError.outputBackpressure
        }
        if startDrain { Task { await self.drain() } }
    }

    private func drain() async {
        while true {
            let item = lock.withLock { () -> Pending? in
                guard state.head < state.pending.count else {
                    state.pending.removeAll(keepingCapacity: true)
                    state.head = 0
                    state.draining = false
                    let waiters = state.waiters
                    state.waiters.removeAll()
                    for waiter in waiters { waiter.resume() }
                    return nil
                }
                let item = state.pending[state.head]
                state.head += 1
                if state.head >= 64 && state.head * 2 >= state.pending.count {
                    state.pending.removeFirst(state.head)
                    state.head = 0
                }
                return item
            }
            guard let item else { return }
            do {
                _ = try await hub.append(
                    executionID: executionID, channel: item.channel, bytes: item.data)
                lock.withLock {
                    if !state.failed { state.queuedBytes -= item.data.count }
                }
            } catch {
                completeFailure(reason: "stream append failed")
                return
            }
        }
    }

    private func completeFailure(reason: String) {
        let completion = lock.withLock { () -> (
            [CheckedContinuation<Void, Error>], Bool
        ) in
            let shouldReport = !state.failureReported
            state.failed = true
            state.failureReported = true
            state.draining = false
            state.pending.removeAll()
            state.head = 0
            state.queuedBytes = 0
            let waiters = state.waiters
            state.waiters.removeAll()
            return (waiters, shouldReport)
        }
        for waiter in completion.0 {
            waiter.resume(throwing: GuestExecutionIOError.outputFailed)
        }
        guard completion.1 else { return }
        Task {
            try? await hub.markFailed(executionID: executionID)
            await failureHandler(reason)
        }
    }
}
