import KoalaSystem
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

final class BoundedSerialFileMirror: @unchecked Sendable {
    private struct State { var written = 0 }
    private let descriptor: Int32
    private let capacity: Int
    private let state = Mutex(State())

    init(descriptor: Int32, capacity: Int = 4 << 20) {
        precondition(descriptor >= 3 && capacity > 0)
        self.descriptor = descriptor
        self.capacity = capacity
    }

    func append(_ data: Data) {
        state.withLock { value in
            let allowed = min(data.count, capacity - value.written)
            guard allowed > 0 else { return }
            data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < allowed {
                    let count = pwrite(
                        descriptor, base.advanced(by: offset), allowed - offset,
                        off_t(value.written + offset))
                    if count < 0 {
                        if errno == EINTR { continue }
                        return
                    }
                    guard count > 0 else { return }
                    offset += count
                }
                value.written += offset
            }
        }
    }
}
