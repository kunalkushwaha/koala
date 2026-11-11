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

    private let lock = NSLock()
    private var open = true
    private var next: UInt64 = 0
    /// Each future still waiting on its task: how to fail it.
    private var pending: [UInt64: () -> Void] = [:]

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

    /// Runs BODY (which schedules on a loop) only while the gate is open;
    /// nil once it has closed.
    func whileOpen<T>(_ body: () -> T) -> T? {
        lock.withLock { open ? body() : nil }
    }

    /// How many futures are still waiting on their tasks.
    var waiting: Int { lock.withLock { pending.count } }

    /// Closes the gate and fails every waiting future. Call while the loops
    /// still run, before they shut down.
    func close() {
        let failures: [() -> Void] = lock.withLock {
            open = false
            let values = Array(pending.values)
            pending.removeAll()
            return values
        }
        failures.forEach { $0() }
    }

    /// A server started again after a stop.
    func reopen() { lock.withLock { open = true } }
}
