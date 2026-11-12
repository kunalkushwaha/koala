import Foundation
@preconcurrency import NIOCore

/// C50 (#450): the only way the server's Swift tasks reach its event loops.
///
/// A task that finishes after the loops have shut down must not schedule on
/// them: SwiftNIO prints "Cannot schedule tasks on an EventLoop that has
/// already shut down" today and will crash instead in a later version. The
/// server closes the gate before it shuts its loops down. Closing fails every
/// future still waiting on a task, on its loop, while the loop is alive; a
/// task that finishes afterwards finds the gate closed and touches nothing.
final class LoopGate: @unchecked Sendable {
    struct Stopping: Error {}

    /// Recursive: `wait` registers a completion under it, and a future that
    /// has already completed may run that completion at once.
    private let lock = NSRecursiveLock()
    private var open = true
    private var next: UInt64 = 0
    /// Each future still waiting on its task: how to fail it.
    private var pending: [UInt64: () -> Void] = [:]
    /// Each task waiting on a loop's future (`wait`): how to resume it. Not
    /// counted in `waiting`: a stream's writer waits as long as the stream
    /// runs, and a stop's drain is for requests, not streams.
    private var waiters: [UInt64: () -> Void] = [:]

    /// `loop.makeFutureWithTask(operation)`, through the gate.
    func makeFutureWithTask<T: Sendable>(
        on loop: any EventLoop, _ operation: @escaping @Sendable () async throws -> T
    ) -> EventLoopFuture<T> {
        let promise = loop.makePromise(of: T.self)
        let id: UInt64? = lock.withLock {
            guard open else { return nil }
            next += 1
            pending[next] = { promise.fail(Stopping()) }
            return next
        }
        guard let id else {
            // Called on the loop (a handler), so failing it schedules nothing.
            promise.fail(Stopping())
            return promise.futureResult
        }
        Task {
            let result: Result<T, Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            lock.withLock {
                // Completed under the lock, so never after `close` returns.
                guard pending.removeValue(forKey: id) != nil else { return }
                promise.completeWith(result)
            }
        }
        return promise.futureResult
    }

    /// `try await future.get()`, through the gate (#457 review, B1).
    /// `get()` from a task registers its callback on the future's loop
    /// (`whenComplete`, so `eventLoop.execute`); here that happens only while
    /// the gate is open. Closing the gate resumes the waiter with `Stopping`,
    /// so a future its stopped loop never completes can't strand the task.
    /// Throws `Stopping` at once, touching nothing, once the gate has closed.
    func wait<T: Sendable>(_ future: EventLoopFuture<T>) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            lock.withLock {
                guard open else { continuation.resume(throwing: Stopping()); return }
                next += 1
                let id = next
                waiters[id] = { continuation.resume(throwing: Stopping()) }
                future.whenComplete { [self] result in
                    // Whoever removes the entry resumes: this, or `close`.
                    let mine = lock.withLock { waiters.removeValue(forKey: id) != nil }
                    if mine { continuation.resume(with: result) }
                }
            }
        }
    }

    /// Runs BODY (which schedules on a loop) only while the gate is open;
    /// nil once it has closed.
    func whileOpen<T>(_ body: () -> T) -> T? {
        lock.withLock { open ? body() : nil }
    }

    /// How many futures are still waiting on their tasks.
    var waiting: Int { lock.withLock { pending.count } }

    /// How many tasks are waiting on a loop's future (`wait`).
    var waitingOnLoops: Int { lock.withLock { waiters.count } }

    /// Closes the gate and fails every waiting future. Call while the loops
    /// still run, before they shut down.
    func close() {
        let failures: [() -> Void] = lock.withLock {
            open = false
            let values = Array(pending.values) + Array(waiters.values)
            pending.removeAll()
            waiters.removeAll()
            return values
        }
        failures.forEach { $0() }
    }

    /// A server started again after a stop.
    func reopen() { lock.withLock { open = true } }
}
