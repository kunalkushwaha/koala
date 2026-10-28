// W17B: asks the guest for figures without ever waiting on it for long.
// The control server answers one connection at a time, so a guest that never
// answers must not hold up `stop`: each call has a deadline, and while one
// call is still out no other is made.
import Foundation

public actor GuestStatisticsGate {
    private var inFlight = false
    private let timeout: Duration

    public init(timeout: Duration = .seconds(2)) { self.timeout = timeout }

    public func run(_ call: @escaping @Sendable () async throws -> GuestStatistics) async -> GuestStatistics {
        guard !inFlight else { return .unavailable("the guest has not answered the last request") }
        inFlight = true
        let task = Task { try await call() }
        // The flag clears when the call itself ends, not at the deadline: a
        // stuck call stays the only one.
        Task { _ = await task.result; self.finish() }
        let once = Once()
        let deadline = timeout
        let outcome: GuestStatistics? = await withCheckedContinuation { continuation in
            Task {
                let result = await task.result
                once.resume(continuation, with: (try? result.get()) ?? .unavailable("the guest refused the request"))
            }
            Task {
                try? await Task.sleep(for: deadline)
                once.resume(continuation, with: nil)
            }
        }
        guard let outcome else {
            task.cancel()
            return .unavailable("the guest did not answer in time")
        }
        return outcome
    }

    private func finish() { inFlight = false }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func resume(_ continuation: CheckedContinuation<GuestStatistics?, Never>, with value: GuestStatistics?) {
            let first = lock.withLock { () -> Bool in
                defer { done = true }
                return !done
            }
            if first { continuation.resume(returning: value) }
        }
    }
}
