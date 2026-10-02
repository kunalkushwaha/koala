import Foundation
import Synchronization

public final class BoundedSerialRing: @unchecked Sendable {
    private struct State { var bytes = Data(); var discarded = 0 }
    private let capacity: Int
    private let state = Mutex(State())

    public init(capacity: Int = 64 << 10) {
        precondition(capacity > 0); self.capacity = capacity
    }

    public func append(_ data: Data) {
        state.withLock { value in
            value.bytes.append(data)
            if value.bytes.count > capacity {
                let excess = value.bytes.count - capacity
                value.bytes.removeFirst(excess); value.discarded += excess
            }
        }
    }

    public var snapshot: (data: Data, discardedBytes: Int) {
        state.withLock { ($0.bytes, $0.discarded) }
    }
}
