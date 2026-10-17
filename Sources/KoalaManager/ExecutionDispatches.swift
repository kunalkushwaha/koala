import Foundation

/// C14: the executions this process is sending to a worker now. An ID is
/// added before its acceptance commits and removed once the worker's answer
/// (or the failure) is back, so a pending execution that is not here, and
/// that its worker doesn't have, was never delivered. Synchronous, so a
/// reader that has seen the committed row sees the ID.
public final class ExecutionDispatches: @unchecked Sendable {
    public static let shared = ExecutionDispatches()

    private let lock = NSLock()
    private var inFlight: [String: Int] = [:]

    public init() {}

    public func contains(_ executionID: String) -> Bool {
        lock.withLock { inFlight[executionID] != nil }
    }

    /// Marks EXECUTIONID as being sent; pair with `end`.
    public func begin(_ executionID: String) {
        lock.withLock { inFlight[executionID, default: 0] += 1 }
    }

    public func end(_ executionID: String) {
        lock.withLock {
            inFlight[executionID, default: 1] -= 1
            if inFlight[executionID] == 0 { inFlight[executionID] = nil }
        }
    }
}
